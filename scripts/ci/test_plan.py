"""Run: uv run --no-project python -m unittest discover -s scripts/ci -p 'test_*.py' -v."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from plan import plan, pull_request_scope

ROOT = Path(__file__).resolve().parents[2]
ALL = {"flutter", "android", "server", "plugin", "admin_ui"}


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for directory in ("client", "server", "dsh-plugin", "admin-ui"):
            (self.root / directory).mkdir()

    def enabled(self, paths):
        return {name for name, value in plan(self.root, paths).items() if value}

    def test_dependency_matrix(self):
        cases = {
            "client/lib/main.dart": {"flutter"},
            "dsh-plugin/uv.lock": {"plugin"},
            "server/src/bb_server/admin.py": {"server", "admin_ui"},
            "server/tests/public_fixture.py": {"server", "admin_ui"},
            "server/probes/public_browser.mjs": {"server", "admin_ui"},
            "server/probes/public_browser_fixture.py": {"server", "admin_ui"},
            "server/uv.lock": {"server", "admin_ui"},
            "server/contract/profile-cases.json": ALL - {"android"},
            "server/contract/chat-v2-openapi.json": ALL - {"android"},
            "server/contract/src/bb_auth_contract/admin.py": ALL - {"android"},
            "server/contract/pyproject.toml": ALL - {"android"},
            "scripts/run_flutter_tests.sh": {"flutter"},
            # Android 构建只在 Android 侧或依赖变化时触发。
            "client/lib/ui/chat/chat_page.dart": {"flutter"},
            "client/android/app/build.gradle.kts": {"flutter", "android"},
            "client/pubspec.lock": {"flutter", "android"},
            ".github/workflows/ci.yml": ALL,
            "scripts/ci/plan.py": ALL,
            "scripts/ci/release_meta.py": ALL,
            "scripts/ci/test_plan.py": ALL,
            "admin-ui/package-lock.json": {"admin_ui"},
            "admin-ui/tests/contract/validate_execute_body.py": {"admin_ui"},
            "README.md": set(),
            "docs/contracts/profile-step2.md": set(),
            "scripts/ci/package-linux.sh": set(),
            ".github/workflows/release.yml": set(),
            "server-old/file.py": set(),
            ".github/workflows/ci.yml.bak": set(),
            "scripts/run_flutter_tests.sh.bak": set(),
        }
        for path, expected in cases.items():
            with self.subTest(path=path):
                self.assertEqual(self.enabled([path]), expected)

    def test_empty_and_union(self):
        self.assertEqual(self.enabled([]), set())
        self.assertEqual(
            self.enabled(["client/a", "dsh-plugin/b"]), {"flutter", "plugin"}
        )

    def test_full_runs_and_missing_subsystems(self):
        self.assertEqual(self.enabled(None), ALL)
        (self.root / "client").rmdir()
        for paths in (
            None,
            [".github/workflows/ci.yml"],
            ["server/contract/cases.json"],
        ):
            self.assertEqual(self.enabled(paths), ALL - {"flutter", "android"})

    def test_large_changes_and_unusual_names(self):
        paths = ["docs/" + "x" * 100 + str(i) for i in range(10000)]
        paths += ["client/new\nfile.dart", "server/contract/空 格.json"]
        self.assertEqual(self.enabled(paths), ALL - {"android"})

    def git(self, *args):
        return subprocess.check_output(
            ["git", *args], cwd=self.root, stderr=subprocess.PIPE
        )

    def init_repo(self):
        self.git("init", "-q")
        self.git("config", "user.email", "ci-test@example.invalid")
        self.git("config", "user.name", "CI scope test")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "core.filemode", "true")
        for directory in ("client", "server", "dsh-plugin", "admin-ui"):
            self.write(f"{directory}/.keep", "")
        (self.root / "client/old.dart").write_text("fixture\n")
        self.write("client/pubspec.yaml", "version: 0.4.4+33\ndependencies:\n  a: 1\n")
        return self.commit("base")

    def write(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")

    def commit(self, label):
        self.git("add", "-A")
        self.git("commit", "-qm", label)
        return self.git("rev-parse", "HEAD").decode().strip()

    def merge(self, base, head):
        self.git("checkout", "--detach", base)
        self.git("merge", "--no-ff", "-qm", "Simulated GitHub PR merge", head)

    def test_real_git_rename_deletion_and_base_only_changes(self):
        ancestor = self.init_repo()
        # Simulate base branch advancing: its change must not enter the PR diff.
        self.write("server/base-only.py", "base\n")
        base = self.commit("base advanced")
        self.git("checkout", "--detach", ancestor)
        (self.root / "client/old.dart").rename(self.root / "moved\nfile.dart")
        head = self.commit("move out of client")
        self.merge(base, head)
        paths, version_only = pull_request_scope(self.root, base, head)
        self.assertFalse(version_only)
        assert paths is not None
        self.assertEqual(set(paths), {"client/old.dart", "moved\nfile.dart"})
        self.assertEqual(self.enabled(paths), {"flutter"})

    def test_version_only_net_diff_with_real_merge(self):
        ancestor = self.init_repo()
        self.write("server/base-only.py", "other base update\n")
        base = self.commit("base advanced")
        self.git("checkout", "--detach", ancestor)
        self.write("client/pubspec.yaml", "version: 0.4.5+34\ndependencies:\n  a: 1\n")
        self.commit("bump")
        self.write("docs/RELEASE-NOTES.md", "Release notes\n")
        self.write("client/CHANGELOG.md", "Changelog\n")
        head = self.commit("notes in a separate commit")
        self.merge(base, head)

        for args in ([], ["--version-only"]):
            result = self.run_plan("pull_request", base, head, *args)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                set(result.stdout.splitlines()),
                {"version_only=true"} | ({f"{key}=false" for key in ALL} if not args else set()),
            )

    def test_version_fast_path_requires_a_valid_version_and_build(self):
        base = self.init_repo()
        cases = {
            "0.4.6-rc.1+35": True,
            "0.4.6+2147479647": True,
            "0.4.6-..+35": False,
            "0.4.6-rc..1+35": False,
            "9223372036854775808.4.6+35": False,
            "0.4.6+0": False,
            "0.4.6+2147479648": False,
            "0.4.6+2147483648": False,
        }
        for value, version_only in cases.items():
            with self.subTest(version=value):
                self.git("checkout", "--detach", base)
                self.write("client/pubspec.yaml", f"version: {value}\ndependencies:\n  a: 1\n")
                head = self.commit("version value only")
                self.merge(base, head)
                result = self.run_plan("pull_request", base, head)
                self.assertEqual(result.returncode, 0, result.stderr)
                enabled = set() if version_only else {"flutter", "android"}
                self.assertEqual(
                    set(result.stdout.splitlines()),
                    {f"version_only={str(version_only).lower()}"}
                    | {f"{key}={str(key in enabled).lower()}" for key in ALL},
                )
                standalone = self.run_plan("pull_request", base, head, "--version-only")
                self.assertEqual(standalone.returncode, 0, standalone.stderr)
                self.assertEqual(standalone.stdout.strip(), f"version_only={str(version_only).lower()}")

    def test_mixed_pr_keeps_normal_targets(self):
        base = self.init_repo()
        cases = [
            ("client/pubspec.yaml", "version: 0.4.5+34\ndependencies:\n  a: 2\n", {"flutter", "android"}),
            ("client/pubspec.yaml", "version: 0.4.5\ndependencies:\n  a: 1\n", {"flutter", "android"}),
            ("client/pubspec.yaml", "version: 0.4.5+34\nversion: 0.4.6+35\n", {"flutter", "android"}),
            ("client/pubspec.yaml", "version: 0.4.5+34\r\ndependencies:\r\n  a: 1\r\n", {"flutter", "android"}),
            ("client/pubspec.lock", "lock", {"flutter", "android"}),
            ("client/assets/new.png", "asset", {"flutter", "android"}),
            ("server/contract/cases.json", "contract", ALL),
            ("scripts/ci/package-linux.sh", "package change", {"flutter", "android"}),
            ("scripts/ci/plan.py", "CI change", ALL),
        ]
        for path, text, expected in cases:
            with self.subTest(path=path, contents=text):
                self.git("checkout", "--detach", base)
                self.write("client/pubspec.yaml", "version: 0.4.5+34\ndependencies:\n  a: 1\n")
                self.write(path, text)
                head = self.commit("mixed")
                self.merge(base, head)
                result = self.run_plan("pull_request", base, head)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    set(result.stdout.splitlines()),
                    {"version_only=false"}
                    | {f"{key}={str(key in expected).lower()}" for key in ALL},
                )

    def test_version_equal_notes_only_or_mode_change_is_ordinary(self):
        base = self.init_repo()
        self.write("client/CHANGELOG.md", "notes only\n")
        head = self.commit("notes only")
        self.merge(base, head)
        self.assertEqual(pull_request_scope(self.root, base, head), (["client/CHANGELOG.md"], False))

        self.git("checkout", "--detach", base)
        self.write("client/pubspec.yaml", "version: 0.4.5+34\ndependencies:\n  a: 1\n")
        (self.root / "client/pubspec.yaml").chmod(0o755)
        head = self.commit("version and mode")
        self.merge(base, head)
        self.assertEqual(pull_request_scope(self.root, base, head), (["client/pubspec.yaml"], False))

    def run_plan(self, event, base, head, *args):
        return subprocess.run(
            [sys.executable, str(ROOT / "scripts/ci/plan.py"), *args],
            cwd=self.root,
            env={**os.environ, "EVENT_NAME": event, "BASE_SHA": base, "HEAD_SHA": head},
            capture_output=True,
            text=True,
            check=False,
        )

    def test_main_dispatch_tag_and_uncertain_pr_use_full_plan(self):
        base = self.init_repo()
        cases = (
            ("pull_request", "", ""),
            ("pull_request", base, "f" * 40),
            ("push", "", ""),
            ("workflow_dispatch", "", ""),
        )
        for event, base, head in cases:
            with self.subTest(event=event, base=base, head=head):
                result = self.run_plan(event, base, head)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    set(result.stdout.splitlines()),
                    {"version_only=false"} | {f"{key}=true" for key in ALL},
                )


if __name__ == "__main__":
    unittest.main()
