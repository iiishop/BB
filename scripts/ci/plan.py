"""Dependency-aware CI scope; stdlib only. Run from the checkout root."""

import os
import subprocess
import sys
from pathlib import Path

from release_meta import PUBSPEC, is_commit_sha, pubspec_version

# A trailing slash means a directory prefix; other entries are exact files.
# Shared fixtures are read by client tests and installed by the Python plugin.
TARGETS = {
    "flutter": (
        "client",
        ("client/", "server/contract/", "scripts/run_flutter_tests.sh"),
    ),
    # Android 构建要真跑 gradle（几分钟），所以只在 Android 侧或依赖变化时
    # 触发，日常改 Dart 代码不付这个成本。
    "android": (
        "client",
        (
            "client/android/",
            "client/pubspec.yaml",
            "client/pubspec.lock",
        ),
    ),
    "server": ("server", ("server/",)),
    "plugin": ("dsh-plugin", ("dsh-plugin/", "server/contract/")),
    # The browser probe runs the real server and imports server/tests fixtures.
    "admin_ui": ("admin-ui", ("admin-ui/", "server/")),
}
COMMON = (
    ".github/workflows/ci.yml",
    "scripts/ci/plan.py",
    "scripts/ci/release_meta.py",
    "scripts/ci/test_plan.py",
)
RELEASE_NOTES = {"docs/RELEASE-NOTES.md", "client/CHANGELOG.md"}


def matches(path, rule):
    return path.startswith(rule) if rule.endswith("/") else path == rule


def plan(root, changed):
    """None means push/dispatch (all existing targets); [] means no PR changes."""
    return {
        name: (root / directory).is_dir()
        and (
            changed is None
            or any(matches(path, rule) for path in changed for rule in COMMON + rules)
        )
        for name, (directory, rules) in TARGETS.items()
    }


def git(root, *args):
    return subprocess.check_output(["git", *args], cwd=root)


def changes_between(root, before, after):
    # NUL preserves unusual paths. With renames disabled each entry has one path.
    raw = git(root, "diff", "--raw", "--no-renames", "-z", before, after, "--")
    parts = raw.rstrip(b"\0").split(b"\0") if raw else []
    return {
        os.fsdecode(path): tuple(header[1:].split()[:2])
        for header, path in zip(parts[::2], parts[1::2], strict=True)
    }


def changed_version(root, changes, before, after):
    """Return the new value when it is the only pubspec edit."""
    if changes.get(PUBSPEC) != (b"100644", b"100644"):
        return None
    if any(
        path not in RELEASE_NOTES or modes not in {
            (b"100644", b"100644"), (b"000000", b"100644"), (b"100644", b"000000")
        }
        for path, modes in changes.items()
        if path != PUBSPEC
    ):
        return None

    old = git(root, "show", f"{before}:{PUBSPEC}")
    new = git(root, "show", f"{after}:{PUBSPEC}")
    try:
        old_value = pubspec_version(old)
        new_value = pubspec_version(new)
    except ValueError:
        return None
    if (
        old_value["value"] != new_value["value"]
        and old[:old_value.start("value")] == new[:new_value.start("value")]
        and old[old_value.end("value"):] == new[new_value.end("value"):]
    ):
        return new_value["value"]
    return None


def pull_request_scope(root, base, head):
    """Return merged PR paths and whether both PR trees prove a version-only change."""
    changed = None
    try:
        if not all(is_commit_sha(sha) for sha in (base, head)):
            raise ValueError("PR event is missing full base/head SHAs")
        merge, *parents = git(root, "rev-list", "--parents", "-n", "1", "HEAD").decode().split()
        if parents != [base, head]:
            raise ValueError("checkout does not match the PR merge parents")
        integrated = changes_between(root, base, merge)
        changed = list(integrated)
        merged_version = changed_version(root, integrated, base, merge)
        if merged_version is None:
            return changed, False
        merge_bases = git(root, "merge-base", "--all", base, head).decode().split()
        if len(merge_bases) != 1:
            raise ValueError("PR does not have a unique merge base")
        ancestor = merge_bases[0]
        proposed_version = changed_version(
            root, changes_between(root, ancestor, head), ancestor, head
        )
        return changed, merged_version == proposed_version
    except (subprocess.CalledProcessError, ValueError) as error:
        print(f"PR scope unavailable: {error}", file=sys.stderr)
        return changed, False


def main():
    root = Path.cwd()
    changed, version_only = None, False
    if os.environ["EVENT_NAME"] == "pull_request":
        changed, version_only = pull_request_scope(
            root, os.environ.get("BASE_SHA", ""), os.environ.get("HEAD_SHA", "")
        )
    print(f"version_only={str(version_only).lower()}")
    if sys.argv[1:] == ["--version-only"]:
        return
    for name, enabled in plan(root, [] if version_only else changed).items():
        print(f"{name}={str(enabled).lower()}")


if __name__ == "__main__":
    main()
