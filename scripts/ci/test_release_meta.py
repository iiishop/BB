"""Release policy regression, executed by the existing CI plan job."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def job(workflow, name):
    return re.search(rf"^  {re.escape(name)}:\n.*?(?=^  [\w-]+:\n|\Z)", workflow.split("\njobs:\n")[1],
                     re.MULTILINE | re.DOTALL)[0]


class ReleaseMetaTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'client').mkdir()
        (self.root / 'client/pubspec.yaml').write_text('version: 0.0.1+2\n')
        self.git("init", "-q", "--template=")
        self.git("remote", "add", "origin", ".")
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")
        self.sha = self.git("rev-parse", "HEAD").strip()

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Release Test", "-c", "user.email=release@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *args],
            cwd=self.root, text=True,
        )

    def run_meta(self, event, ref_type, ref_name, sha=None):
        return subprocess.run(
            [sys.executable, str(ROOT / 'scripts/ci/release_meta.py')],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, 'EVENT': event, 'REF_TYPE': ref_type,
                 'REF_NAME': ref_name, 'GITHUB_SHA': sha or self.sha},
        )

    def test_main_push_cannot_package(self):
        result = self.run_meta('push', 'branch', 'main')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')

    def test_full_sha_and_build_number_are_required(self):
        for sha in (self.sha[:12], "f" * 40):
            result = self.run_meta("workflow_dispatch", "branch", "main", sha)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
        for invalid in ("version: 0.0.1\n", "version: 0.0.1+2\nversion: 0.0.1+3\n"):
            (self.root / "client/pubspec.yaml").write_text(invalid)
            self.assertNotEqual(self.run_meta("push", "tag", "v0.0.1").returncode, 0)

    def test_only_matching_tag_push_publishes(self):
        result = self.run_meta('push', 'tag', 'v0.0.1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('publish=true', result.stdout)
        self.assertIn('package_version=0.0.1\n', result.stdout)
        self.assertIn(f'commit_sha={self.sha}\n', result.stdout)
        result = self.run_meta('push', 'tag', 'v9.9.9')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, '')

    def test_version_cli_and_tag_share_version_validation(self):
        cases = {
            "0.4.6-rc.1+35": True,
            "0.4.6+2147479647": True,
            "0.4.6-..+35": False,
            "0.4.6+2147479648": False,
            "0.4.6+2147483648": False,
        }
        for value, valid in cases.items():
            with self.subTest(version=value):
                (self.root / "client/pubspec.yaml").write_text(f"version: {value}\n")
                version, _build = value.split("+")
                quick = subprocess.run(
                    [sys.executable, str(ROOT / "scripts/ci/release_meta.py"), "--version"],
                    cwd=self.root, capture_output=True, text=True,
                )
                tag = self.run_meta("push", "tag", f"v{version}")
                for result in (quick, tag):
                    self.assertEqual(result.returncode == 0, valid, result.stderr)
                if valid:
                    self.assertEqual(quick.stdout.strip(), version)
                    self.assertIn(f"version={version}\n", tag.stdout)
                else:
                    self.assertEqual(quick.stdout, "")
                    self.assertEqual(tag.stdout, "")

    def test_ci_plan_runs_only_policy_suite_for_pure_version(self):
        plan_job = job((ROOT / ".github/workflows/ci.yml").read_text(), "plan")
        steps = plan_job.split("\n      - ")
        gate = next(step for step in steps if step.startswith("id: gate\n"))
        self.assertIn('scripts/ci/plan.py >> "$GITHUB_OUTPUT"', gate)
        self.assertNotIn("unittest", gate)
        policy, full = [step for step in steps if "python3 -m unittest" in step]
        self.assertIn("if: steps.gate.outputs.version_only == 'true'\n", policy)
        self.assertIn("working-directory: scripts/ci\n", policy)
        self.assertIn("run: python3 -m unittest -v test_plan test_release_meta", policy)
        self.assertIn("if: steps.gate.outputs.version_only != 'true'\n", full)
        self.assertIn("run: python3 -m unittest discover -s scripts/ci -p 'test_*.py' -v", full)
        validation = next(step for step in steps if "scripts/ci/release_meta.py --version" in step)
        self.assertNotIn("\n        if:", validation)

    def test_dispatch_even_on_tag_never_publishes(self):
        for ref_type, ref_name in [('branch', 'main'), ('tag', 'v0.0.1')]:
            result = self.run_meta('workflow_dispatch', ref_type, ref_name)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('publish=false', result.stdout)
            self.assertIn(f'package_version=0.0.1.test.{self.sha[:12]}\n', result.stdout)
            self.assertIn(f'commit_sha={self.sha}\n', result.stdout)

    def run_artifacts(self, operation):
        return subprocess.run(
            [sys.executable, str(ROOT / "scripts/ci/release_artifacts.py"), operation, "dist"],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, "VERSION": "0.0.1", "SOURCE_SHA": self.sha},
        )

    def test_artifact_collection_and_roundtrip_require_exact_release(self):
        self.git("tag", "-am", "Release fixture", "v0.0.1")
        names = {
            "bb_0.0.1_amd64.deb", "bb-0.0.1-1.x86_64.rpm", "bb-0.0.1-linux-x86_64.tar.gz",
            "bb-bin-0.0.1-1-x86_64.pkg.tar.zst", "bb-0.0.1-windows-x64.zip", "bb-0.0.1-macos.zip",
            "bb-0.0.1-android-arm64-v8a.apk", "bb-0.0.1-android-armeabi-v7a.apk",
            "bb-0.0.1-android-x86_64.apk", "bb-0.0.1-android.aab",
        }
        dist = self.root / "dist"
        dist.mkdir()
        for name in names:
            (dist / name).write_text(name)
        arm64 = dist / "bb-0.0.1-android-arm64-v8a.apk"
        arm64.unlink()
        self.assertNotEqual(self.run_artifacts("collect").returncode, 0)
        arm64.write_text(arm64.name)
        manual = dist / "bb-0.0.1.test.123456789012-android-arm64-v8a.apk"
        manual.touch()
        self.assertNotEqual(self.run_artifacts("collect").returncode, 0)
        manual.unlink()

        collected = self.run_artifacts("collect")
        self.assertEqual(collected.returncode, 0, collected.stderr)
        self.assertEqual({line.split("./", 1)[1] for line in collected.stdout.splitlines()}, names)
        self.assertEqual(self.run_artifacts("verify").returncode, 0)
        arm64.write_text("corrupt")
        self.assertNotEqual(self.run_artifacts("verify").returncode, 0)
        arm64.write_text(arm64.name)

        # A moved tag fails even though the original event checkout still exists.
        self.git("commit", "--allow-empty", "-qm", "other commit")
        self.git("tag", "-f", "v0.0.1")
        self.git("checkout", "--detach", self.sha)
        result = self.run_artifacts("verify")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no longer resolves to SOURCE_SHA", result.stderr)

    def test_workflow_release_requires_same_sha_ci(self):
        release = (ROOT / '.github/workflows/release.yml').read_text()
        ci = (ROOT / '.github/workflows/ci.yml').read_text()
        self.assertIn('  workflow_call:', ci)
        self.assertIn('uses: ./.github/workflows/ci.yml', release)
        self.assertIn('needs: [meta, ci, linux, arch, windows, macos, android]', release)
        self.assertNotIn('DISPATCH_PUBLISH', release)
        self.assertIn('--repo "$GITHUB_REPOSITORY"', release)
        self.assertIn('flutter test test/ffmpeg_tool_test.dart test/chat_clipboard_paste_test.dart', release)
        # The release job takes the pinned dependency asset instead of compiling
        # FFmpeg twice per release. Integrity still comes from verify(): archive
        # hash, tree digest, build-script byte equality and the measured EXE hash.
        self.assertIn('ffmpeg_cache.py fetch', release)
        self.assertIn('ffmpeg_cache.py verify', release)
        self.assertIn('FFMPEG_SOURCE: asset', release)
        self.assertIn('package_windows.py', release)
        self.assertNotIn('build_ffmpeg_windows.sh --sources', release)

        release_triggers = release.split("\non:\n", 1)[1].split("\n\n", 1)[0]
        self.assertEqual(release_triggers, "  push:\n    tags: ['v*']\n  workflow_dispatch:")
        self.assertIn("if: needs.meta.outputs.publish == 'true'", job(release, "ci"))
        self.assertIn("release_android: true", job(release, "ci"))
        self.assertIn("if: needs.plan.outputs.android == 'true' && !inputs.release_android",
                      job(ci, "android-apk"))
        self.assertIn("branches: [main]", ci)
        self.assertIn("types: [opened, synchronize, reopened, ready_for_review]", ci)
        self.assertIn(":app:testUpdateInstaller", job(ci, "android-apk"))
        self.assertIn("name: bb-android-arm64-test-package", job(ci, "android-apk"))

        android = job(release, "android")
        for validation in (
            ":app:testUpdateInstaller", "--split-per-abi", "flutter build appbundle --release",
            "arm64-v8a armeabi-v7a x86_64", '"$apksigner" verify "$apk"',
            "lib/arm64-v8a/libapp.so", "dist/*.apk", "dist/*.aab",
        ):
            self.assertIn(validation, android)
        for name in ("linux", "arch", "windows", "macos", "android", "release", "verify"):
            self.assertIn("${{ needs.meta.outputs.commit_sha }}", job(release, name))
        self.assertIn("if: needs.meta.outputs.publish == 'true'", job(release, "release"))
        self.assertIn("needs: [meta, release]", job(release, "verify"))
        self.assertIn("release_artifacts.py collect dist", job(release, "release"))
        self.assertIn("target_commitish: ${{ needs.meta.outputs.commit_sha }}", job(release, "release"))
        self.assertIn("release_artifacts.py verify dl", job(release, "verify"))

    def test_platform_workflows_use_linux_pr_gate_and_keep_non_pr_entry(self):
        for file, package, event_check, runner, name in (
            ("windows-test-package.yml", "windows-test-package",
             "github.event_name == 'workflow_dispatch'", "windows", "Windows 自带 FFmpeg 测试包"),
            ("macos-package.yml", "macos",
             "github.event_name != 'pull_request'", "macos", "Build and verify macOS ZIP"),
        ):
            with self.subTest(file=file):
                workflow = (ROOT / ".github/workflows" / file).read_text()
                scope = job(workflow, "scope")
                self.assertIn("if: github.event_name == 'pull_request'", scope)
                self.assertIn("runs-on: ubuntu-latest", scope)
                self.assertIn("fetch-depth: 0", scope)
                self.assertIn("plan.py --version-only", scope)
                self.assertIn("github.event.pull_request.base.sha", scope)
                self.assertIn("github.event.pull_request.head.sha", scope)
                build = job(workflow, package)
                for condition in ("needs: scope", "needs.scope.result == 'success'",
                                  "needs.scope.outputs.version_only == 'false'", event_check):
                    self.assertIn(condition, build)
                self.assertIn(f"runs-on: {runner}-latest", build)
                self.assertIn(f"name: {name}", build)


if __name__ == '__main__':
    unittest.main()
