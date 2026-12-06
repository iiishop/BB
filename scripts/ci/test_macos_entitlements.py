import plistlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from verify_macos_entitlements import verify


class ReleaseEntitlementsTest(unittest.TestCase):
    release = Path(__file__).resolve().parents[2] / "client/macos/Runner/Release.entitlements"

    def test_release_entitlements_allow_incoming_and_outgoing_connections(self):
        verify(self.release)

    def test_rejects_missing_or_added_entitlements(self):
        for key, replacement in (
            ("com.apple.security.app-sandbox", False),
            ("com.apple.security.network.server", False),
            ("com.apple.security.cs.allow-jit", True),
        ):
            with self.subTest(key=key), TemporaryDirectory() as directory:
                entitlements = plistlib.loads(self.release.read_bytes())
                entitlements[key] = replacement
                path = Path(directory) / "signed.plist"
                path.write_bytes(plistlib.dumps(entitlements))
                with self.assertRaisesRegex(ValueError, key):
                    verify(path)

    def test_rejects_a_signature_without_the_outgoing_entitlement(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "signed.plist"
            path.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True}))
            with self.assertRaisesRegex(ValueError, r"com\.apple\.security\.network\.client"):
                verify(path)

    def test_rejects_a_signature_without_the_folder_picker_entitlement(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "signed.plist"
            path.write_bytes(plistlib.dumps({
                "com.apple.security.app-sandbox": True,
                "com.apple.security.network.client": True,
            }))
            with self.assertRaisesRegex(ValueError, r"com\.apple\.security\.files\.user-selected"):
                verify(path)
