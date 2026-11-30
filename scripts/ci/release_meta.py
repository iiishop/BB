"""Fail-closed release metadata. Run from the repository root (stdlib only)."""
import os
import re
import subprocess
import sys
from pathlib import Path

PUBSPEC = "client/pubspec.yaml"
VERSION_LINE = re.compile(
    rb"^version: (?P<value>(?P<version>(?P<core>[0-9]+\.[0-9]+\.[0-9]+)"
    rb"(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)\+(?P<build>[0-9]+))[ \t]*\r?$",
    re.MULTILINE,
)
VERSION_KEY = re.compile(rb"""^(?:version|"version"|'version')[ \t]*:""", re.MULTILINE)
DART_MAX_INT = (1 << 63) - 1
# Flutter 3.47.9 adds 4000 to the x86_64 split APK versionCode, as a Kotlin Int.
ANDROID_MAX_SPLIT_BUILD = (1 << 31) - 1 - 4000


def pubspec_version(contents):
    match = VERSION_LINE.search(contents)
    if match is None or len(VERSION_KEY.findall(contents)) != 1:
        raise ValueError("pubspec must contain one semantic version and build number")
    if any(int(part) > DART_MAX_INT for part in match["core"].split(b".")):
        raise ValueError("pubspec version components must fit a Dart int")
    if not 1 <= int(match["build"]) <= ANDROID_MAX_SPLIT_BUILD:
        raise ValueError(f"pubspec build number must be 1..{ANDROID_MAX_SPLIT_BUILD} for Android split APKs")
    return match


def is_commit_sha(sha):
    return re.fullmatch(r"[0-9a-f]{40}", sha) is not None


def checkout_version():
    return pubspec_version(Path(PUBSPEC).read_bytes())["version"].decode("ascii")


def main():
    version = checkout_version()
    sha = os.environ['GITHUB_SHA']
    if not is_commit_sha(sha):
        raise ValueError('GITHUB_SHA must be a full commit SHA')
    if subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip() != sha:
        raise ValueError("checkout does not match GITHUB_SHA")
    event = os.environ['EVENT']
    ref_type = os.environ['REF_TYPE']
    if event != "workflow_dispatch" and (event, ref_type) != ("push", "tag"):
        raise ValueError("release packaging requires a tag push or manual dispatch")
    publish = event == 'push'
    if publish and os.environ['REF_NAME'] != f'v{version}':
        raise ValueError('tag must match pubspec version')
    print(f'version={version}')
    print('has_client=true')
    print(f'publish={str(publish).lower()}')
    # Dots work in deb/rpm/Arch versions; hyphens do not work in rpm Version.
    print(f'package_version={version}' + ('' if publish else f'.test.{sha[:12]}'))
    print(f'commit_sha={sha}')
    print(f'short_sha={sha[:12]}')


if __name__ == '__main__':
    if sys.argv[1:] == ["--version"]:
        print(checkout_version())
    else:
        main()
