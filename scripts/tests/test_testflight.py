import base64
from pathlib import Path
import plistlib
import re
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import lipsync_build as lb  # noqa: E402
import testflight as tf  # noqa: E402

TEAM, BUNDLE = "ABCDE12345", "com.example.lipsync.capture"
FEED = "https://github.com/cawd/lipsync/releases/download/ota-release/manifest-release-1.multipart"


class TestFlightTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "Config").mkdir()
        (self.root / "Config/release.env").write_text(f"LIPSYNC_PHONE_TEAM_ID={TEAM}\n")

    def config(self, **env):
        return lb.Config(root=self.root, environ=env)

    def app(self, info=None, expo=None, privacy=None):
        app = self.root / "LipSync.app"
        app.mkdir(exist_ok=True)
        lb.write_plist(app / "Info.plist", {
            "CFBundleIdentifier": BUNDLE, "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "100",
            "LipSyncChannel": "release", "NSBonjourServices": ["_lipsync._tcp"], "UIDeviceFamily": [1],
            "ITSAppUsesNonExemptEncryption": False, "NSCameraUsageDescription": "c",
            "NSLocalNetworkUsageDescription": "n", "CFBundleIcons": {"CFBundlePrimaryIcon": {"CFBundleIconName": "i"}},
            **(info or {})})
        lb.write_plist(app / "Expo.plist", {
            "EXUpdatesEnabled": True, "EXUpdatesRuntimeVersion": "release-1", "EXUpdatesURL": FEED,
            "EXUpdatesCodeSigningCertificate": "-----BEGIN CERTIFICATE-----", **(expo or {})})
        lb.write_plist(app / "PrivacyInfo.xcprivacy", privacy or {
            "NSPrivacyTracking": False,
            "NSPrivacyAccessedAPITypes": [{"NSPrivacyAccessedAPIType": f"NSPrivacyAccessedAPICategory{c}",
                                           "NSPrivacyAccessedAPITypeReasons": ["X"]} for c in tf.PRIVACY_CATEGORIES]})
        (app / "main.jsbundle").write_bytes(b"js")
        return app

    def problems(self, app, updates="require"):
        return tf.problems(app, BUNDLE, "1.0.0", "100", updates)

    def test_committed_settings(self):
        config = lb.Config(environ={}, local=False)
        config.xcconfig = {}
        self.assertRegex(tf.team_id(config), r"^[A-Z0-9]{10}$")
        self.assertTrue(tf.bundle_id(config).endswith(".lipsync.capture"))
        source = (lb.ROOT / "Mobile/app.config.ts").read_text()
        self.assertIn("usesNonExemptEncryption: false", source)
        declared = re.findall(r"NSPrivacyAccessedAPICategory(\w+)", source)
        self.assertEqual(sorted(declared), sorted(tf.PRIVACY_CATEGORIES))

    def test_team_is_pinned(self):
        self.assertEqual(tf.team_id(self.config(), self.root), TEAM)
        for env in ({"APPLE_TEAM_ID": "OTHER12345"}, {"LIPSYNC_PHONE_TEAM_ID": "OTHER12345"}):
            with self.assertRaises(lb.Failure):
                tf.team_id(self.config(**env), self.root)
        config = self.config()
        config.xcconfig = {"DEVELOPMENT_TEAM": "OTHER12345"}
        with self.assertRaises(lb.Failure):
            tf.team_id(config, self.root)
        (self.root / "Config/release.env").write_text("")
        with self.assertRaises(lb.Failure):
            tf.team_id(self.config(APPLE_TEAM_ID=TEAM), self.root)

    def test_build_number(self):
        build = lb.default_build()
        self.assertEqual(tf.parse_build(build), build)
        for bad in ("", "0", "1.2", "abc", "-3"):
            with self.assertRaises(lb.Failure):
                tf.parse_build(bad)

    def test_updates_required_for_upload(self):
        with self.assertRaises(lb.Failure):
            tf.updates_mode(False, False, self.root)
        self.assertEqual(tf.updates_mode(True, False, self.root), "off")
        with mock.patch.object(tf, "warn"):
            self.assertEqual(tf.updates_mode(False, True, self.root), "off")
        (self.root / "Mobile/certs").mkdir(parents=True)
        (self.root / "Mobile/certs/release.crt").write_text("c")
        self.assertEqual(tf.updates_mode(False, False, self.root), "require")

    def test_credentials(self):
        config = self.config()
        self.assertEqual(tf.credentials(config, self.root, {}), [])
        ids = {"APPLE_API_KEY_ID": "K", "APPLE_API_ISSUER_ID": "I"}
        with self.assertRaises(lb.Failure):
            tf.credentials(config, self.root, ids)
        secret = b"-----BEGIN PRIVATE KEY-----"
        for value in (secret.decode(), base64.b64encode(secret).decode()):
            auth = tf.credentials(config, self.root, {**ids, "APPLE_API_KEY_P8": value})
            self.assertEqual(Path(auth[1]).read_bytes(), secret)
            self.assertEqual(Path(auth[1]).stat().st_mode & 0o777, 0o600)
            self.assertEqual(auth[3::2], ["K", "I"])
        with self.assertRaises(lb.Failure) as caught:
            tf.credentials(config, self.root, {**ids, "APPLE_API_KEY_P8": "not a key!"})
        self.assertNotIn("not a key!", str(caught.exception))

    def test_build_env(self):
        noisy = {"EXPO_PUBLIC_LIPSYNC_MOCK": "1", "LIPSYNC_OTA_TEST": "1", "APPLE_API_KEY_P8": "s",
                 "LIPSYNC_CHANNEL": "lab"}
        with mock.patch.dict("os.environ", noisy):
            env = tf.build_env(TEAM, "1.0.0", "100", "require", ["a", "/k", "b", "K", "c", "I"])
        for gone in ("EXPO_PUBLIC_LIPSYNC_MOCK", "LIPSYNC_OTA_TEST", "APPLE_API_KEY_P8"):
            self.assertNotIn(gone, env)
        self.assertEqual((env["LIPSYNC_CHANNEL"], env["LIPSYNC_BUILD"], env["APPLE_API_KEY_PATH"]),
                         ("release", "100", "/k"))

    def test_app_checks(self):
        self.assertEqual(self.problems(self.app()), [])
        self.assertTrue(self.problems(self.app(), "off"))
        for change in ({"info": {"LipSyncChannel": "lab"}}, {"info": {"ITSAppUsesNonExemptEncryption": True}},
                       {"info": {"CFBundleVersion": "1"}}, {"info": {"CFBundleIcons": {}}},
                       {"expo": {"EXUpdatesEnabled": False}}, {"expo": {"EXUpdatesCodeSigningCertificate": ""}},
                       {"expo": {"EXUpdatesURL": "http://127.0.0.1:8787/ota-release/manifest-release-1.multipart"}},
                       {"expo": {"EXUpdatesURL": FEED.replace("release-1", "lab-1")}},
                       {"privacy": {"NSPrivacyTracking": False}}):
            self.assertTrue(self.problems(self.app(**change)), change)
        framework = self.app() / "Frameworks/SDWebImage.framework"
        framework.mkdir(parents=True)
        self.assertTrue(self.problems(self.root / "LipSync.app"))
        (framework / "PrivacyInfo.xcprivacy").write_text("")
        self.assertEqual(self.problems(self.root / "LipSync.app"), [])
        (self.app() / "OroSenseFront.mlmodelc").mkdir()
        self.assertTrue(self.problems(self.root / "LipSync.app"))

    def test_signature_checks(self):
        details = f"Authority=Apple Distribution: Someone ({TEAM})\nTeamIdentifier={TEAM}\n"
        good = {"application-identifier": f"{TEAM}.{BUNDLE}", "get-task-allow": False, "beta-reports-active": True}
        self.assertEqual(tf.signature_problems(details, good, TEAM, BUNDLE, True), [])
        self.assertTrue(tf.signature_problems(details, good, "OTHER12345", BUNDLE))
        dev = f"Authority=Apple Development: Someone (X)\nTeamIdentifier={TEAM}\n"
        self.assertEqual(tf.signature_problems(dev, good, TEAM, BUNDLE), [])
        self.assertTrue(tf.signature_problems(dev, good, TEAM, BUNDLE, True))
        self.assertTrue(tf.signature_problems(details, {**good, "get-task-allow": True}, TEAM, BUNDLE, True))

    def test_export_options(self):
        options = plistlib.loads(plistlib.dumps(tf.export_options(TEAM, False)))
        self.assertEqual((options["destination"], options["teamID"], options["method"]),
                         ("export", TEAM, "app-store-connect"))
        self.assertNotIn("testFlightInternalTestingOnly", options)
        options = tf.export_options(TEAM, True, True)
        self.assertEqual(options["destination"], "upload")
        self.assertTrue(options["testFlightInternalTestingOnly"])

    def test_dirty_source_is_refused(self):
        with self.assertRaises(lb.Failure):
            tf.check_source("", True, self.root)
        tf.check_source("a" * 40, True, self.root)


if __name__ == "__main__":
    unittest.main()
