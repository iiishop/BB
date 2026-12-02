"""Exercise the same Git diff and ignore rules used by the documentation gate."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from check_docs import ALLOWED_MARKDOWN


REPO = Path(__file__).resolve().parents[2]
CHECK = Path(__file__).with_name("check_docs.py").resolve()
REJECTED = (
    "notes with\nnewline.md",
    "docs/evidence/screenshot.png",
    "Docs/Evidence/trace.json",
    "docs/contracts/dea475-operation-association-evidence/probe.py",
    "server/contract/draft.MD",
)


class DocumentationGateTests(unittest.TestCase):
    def setUp(self):
        worktree = tempfile.TemporaryDirectory()
        self.addCleanup(worktree.cleanup)
        self.root = Path(worktree.name)
        self.git("init", "-q")
        self.git("config", "user.email", "ci@example.invalid")
        self.git("config", "user.name", "CI test")
        self.write(".gitignore", (REPO / ".gitignore").read_text(encoding="utf-8"))
        self.write("docs/evidence/old.json")
        self.write("draft.md")
        self.write("move-me.py")
        self.base = self.commit()

    def git(self, *args, check=True):
        return subprocess.run(
            ["git", *args], cwd=self.root, check=check, capture_output=True, text=True
        )

    def write(self, name, content="test content\n"):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")

    def commit(self):
        self.git("add", "-Af")
        self.git("commit", "-qm", "Test revision")
        return self.git("rev-parse", "HEAD").stdout.strip()

    def check_docs(self, base=None):
        return subprocess.run(
            [sys.executable, str(CHECK), base if base is not None else self.base],
            cwd=self.root, check=False, capture_output=True, text=True,
        )

    def test_passes_white_list_code_and_cleanup(self):
        self.git("rm", "docs/evidence/old.json", "draft.md")
        for path in sorted(ALLOWED_MARKDOWN | {"server/contract/schema.json", "src/new.py"}):
            self.write(path)
            ignored = self.git("check-ignore", "--no-index", "-q", path, check=False)
            self.assertEqual(ignored.returncode, 1, path)
        self.commit()
        result = self.check_docs()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_rejects_renamed_added_and_modified_paths(self):
        self.git("mv", "-f", "move-me.py", "renamed.md")
        self.write("draft.md", "updated draft\n")
        for path in REJECTED:
            self.write(path)
            ignored = self.git("check-ignore", "--no-index", "-q", path, check=False)
            self.assertEqual(ignored.returncode, 0, path)
        self.commit()
        result = self.check_docs()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for path in (*REJECTED, "renamed.md", "draft.md"):
            self.assertIn(f"Disallowed path: {path!r}", result.stdout)

    def test_invalid_base_fails(self):
        self.assertNotEqual(self.check_docs("missing-ref").returncode, 0)
