"""Check the release source and the exact set of public assets."""

import argparse
import hashlib
import os
import subprocess
from pathlib import Path

from release_meta import is_commit_sha


def release_files(version):
    arch_version = version.replace("-", "_")
    return {
        f"bb_{version}_amd64.deb",
        f"bb-{version}-1.x86_64.rpm",
        f"bb-{version}-linux-x86_64.tar.gz",
        f"bb-bin-{arch_version}-1-x86_64.pkg.tar.zst",
        f"bb-{version}-windows-x64.zip",
        f"bb-{version}-macos.zip",
        f"bb-{version}-android-arm64-v8a.apk",
        f"bb-{version}-android-armeabi-v7a.apk",
        f"bb-{version}-android-x86_64.apk",
        f"bb-{version}-android.aab",
    }


def manifest(directory, version, verify=False):
    expected = release_files(version)
    expected_entries = expected | {"SHA256SUMS"} if verify else expected
    entries = {path.name: path for path in directory.iterdir()}
    if entries.keys() != expected_entries or any(
        path.is_symlink() or not path.is_file() or path.stat().st_size == 0
        for path in entries.values()
    ):
        raise ValueError(
            f"unexpected release assets: expected {sorted(expected_entries)}, got {sorted(entries)}"
        )
    lines = []
    for name in sorted(expected):
        with (directory / name).open("rb") as package:
            lines.append(f"{hashlib.file_digest(package, 'sha256').hexdigest()}  ./{name}\n")
    return "".join(lines)


def verify_commit(version, sha):
    if not is_commit_sha(sha):
        raise ValueError("SOURCE_SHA must be a full commit SHA")
    checkout = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    if checkout != sha:
        raise ValueError("release checkout differs from SOURCE_SHA")
    ref = f"refs/tags/v{version}"
    peeled = f"{ref}^{{}}"
    output = subprocess.check_output(
        ["git", "ls-remote", "--exit-code", "origin", ref, peeled], text=True
    )
    refs = {name: oid for oid, name in (line.split("\t") for line in output.splitlines())}
    if refs.get(peeled, refs.get(ref)) != sha:
        raise ValueError(f"{ref} no longer resolves to SOURCE_SHA")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("collect", "verify"))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    version = os.environ["VERSION"]
    verify_commit(version, os.environ["SOURCE_SHA"])
    verify = args.operation == "verify"
    checksums = manifest(args.directory, version, verify)
    checksum_file = args.directory / "SHA256SUMS"
    if verify:
        if checksum_file.read_text(encoding="ascii") != checksums:
            raise ValueError("downloaded release assets differ from SHA256SUMS")
    else:
        checksum_file.write_text(checksums, encoding="ascii")
    print(checksums, end="")


if __name__ == "__main__":
    main()
