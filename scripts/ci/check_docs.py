"""Check documentation paths in the PR merge checkout against its base."""

import os
import subprocess
import sys


ALLOWED_MARKDOWN = {
    "README.md",
    "AGENTS.md",
    "DESIGN.md",
    "admin-ui/README.md",
    "client/README.md",
    "client/CHANGELOG.md",
    "client/android/updater_test/README.md",
    "client/lib/services/mermaid_fonts/README.md",
    "server/README.md",
    "docs/RELEASE-NOTES.md",
    "server/contract/chat-app-v1.md",
    "server/contract/chat-markdown.md",
    "server/contract/federation-chat-v1.md",
    "server/contract/federation-directory-v1.md",
    "server/contract/federation-lifecycle-v1.md",
    "server/contract/federation-media-v1.md",
    "server/contract/federation-pairing-events-v1.md",
    "server/contract/federation-recovery-v1.md",
    "server/contract/federation-unpair-v1.md",
    "server/contract/federation-v1.md",
    "server/contract/mentions.md",
    "server/contract/profile-cover.md",
    "server/contract/replies.md",
}
EVIDENCE_DIRS = (
    "docs/evidence",
    "docs/contracts/dea475-operation-association-evidence",
)


def forbidden(path):
    lowered = path.lower()
    return any(
        lowered == directory or lowered.startswith(directory + "/")
        for directory in EVIDENCE_DIRS
    ) or (lowered.endswith(".md") and path not in ALLOWED_MARKDOWN)


def main(base):
    # Treat renames as delete + add so the destination is always checked.
    changed = subprocess.check_output(
        ["git", "diff", "--name-only", "--no-renames", "--diff-filter=d",
         "-z", base, "HEAD", "--"]
    )
    rejected = [path for path in os.fsdecode(changed).split("\0") if forbidden(path)]
    if rejected:
        print("Move documentation to the BB knowledge base and evidence to the Multica issue.")
        for path in rejected:
            print(f"Disallowed path: {path!r}")
        return 1
    print("Documentation paths pass the PR check.")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2 or not sys.argv[1]:
        sys.exit("Usage: check_docs.py BASE_SHA")
    sys.exit(main(sys.argv[1]))
