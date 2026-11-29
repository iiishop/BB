"""Fetch and prepare only the fixed BB main lineage, using a private Git store."""

import os
import re
import shutil
import subprocess
import sys

MAIN_URL = "https://github.com/iiishop/BB"
MAIN_REF = "refs/bb/main"
SHA_PATTERN = re.compile(r"[0-9a-f]{40}")


def executable_environment():
    # Do not inherit Git/uv overrides, Python imports, proxy credentials, or git helpers.
    names = (
        "PATH",
        "HOME",
        "USERPROFILE",
        "SystemRoot",
        "WINDIR",
        "TEMP",
        "TMP",
        "TMPDIR",
        "LOCALAPPDATA",
        "APPDATA",
        "LANG",
    )
    return {name: os.environ[name] for name in names if name in os.environ}


class MainSource:
    def __init__(self, root, *, remote=MAIN_URL):
        self.root = root
        self.objects = root / "objects.git"
        self.remote = remote
        self.git = shutil.which("git")
        self.uv = shutil.which("uv")
        self.env = executable_environment()

    def command(self, *args, checkout=None, timeout=25, ok=(0,)):
        if not self.git:
            raise OSError("git unavailable")
        protocol = "https" if self.remote == MAIN_URL else "file"
        base = [
            self.git,
            "-c",
            f"core.hooksPath={self.root / 'no-hooks'}",
            "-c",
            "protocol.allow=never",
            "-c",
            f"protocol.{protocol}.allow=always",
            "-c",
            "http.followRedirects=false",
            "-c",
            "http.sslVerify=true",
            "-c",
            "fetch.fsckObjects=true",
            "-c",
            "core.fsmonitor=false",
        ]
        base += ["-C", str(checkout)] if checkout else [f"--git-dir={self.objects}"]
        result = subprocess.run(
            [*base, *args],
            cwd=self.root,
            check=False,
            capture_output=True,
            timeout=timeout,
            env={
                **self.env,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_TERMINAL_PROMPT": "0",
                "GIT_NO_REPLACE_OBJECTS": "1",
            },
        )
        if result.returncode not in ok:
            raise OSError("git operation failed")
        return result.returncode, result.stdout

    def start(self):
        self.command("init", "--bare", "--template=")

    def fetch(self):
        # The forced ref update records a rewritten main so ancestry can reject it.
        self.command(
            "fetch",
            "--no-tags",
            "--no-recurse-submodules",
            self.remote,
            f"+refs/heads/main:{MAIN_REF}",
        )
        sha = self.command("rev-parse", "--verify", MAIN_REF + "^{commit}")[1]
        value = sha.decode("ascii").strip()
        if not SHA_PATTERN.fullmatch(value):
            raise OSError("main did not resolve to a commit")
        return value

    def ancestor(self, earlier, later):
        if not all(SHA_PATTERN.fullmatch(sha) for sha in (earlier, later)):
            raise ValueError("Invalid commit")
        return (
            self.command("merge-base", "--is-ancestor", earlier, later, ok=(0, 1))[0]
            == 0
        )

    def checkout(self, sha):
        if not SHA_PATTERN.fullmatch(sha):
            raise ValueError("Invalid commit")
        return self.root / f"source-{sha}"

    def checkout_status(self, sha):
        checkout = self.checkout(sha)
        head = self.command("rev-parse", "--verify", "HEAD", checkout=checkout)[1]
        if head.strip() != sha.encode("ascii"):
            return "local_diverged"
        dirty = self.command(
            "status",
            "--porcelain=v1",
            "--untracked-files=all",
            "--ignore-submodules=none",
            checkout=checkout,
        )[1]
        return "local_modified" if dirty else None

    def prepare(self, sha):
        checkout = self.checkout(sha)
        if not checkout.exists():
            self.command("worktree", "prune")
            self.command("worktree", "add", "--detach", str(checkout), sha)
        if self.checkout_status(sha) or not self.uv:
            raise OSError("Unusable checkout")
        subprocess.run(
            [
                self.uv,
                "--no-config",
                "--no-python-downloads",
                "sync",
                "--locked",
                "--no-dev",
                "--no-editable",
                "--project",
                str(checkout / "server"),
                "--python",
                sys._base_executable,
            ],
            cwd=checkout,
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env={**self.env, "UV_NO_ENV_FILE": "1"},
            timeout=180,
        )
        if self.checkout_status(sha):
            raise OSError("Checkout changed during preparation")
        return checkout

    def python(self, sha):
        venv = self.checkout(sha) / "server/.venv"
        return venv / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
