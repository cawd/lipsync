import base64
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import lipsync_build as lb  # noqa: E402
import preflight  # noqa: E402
import publish  # noqa: E402

KEY = base64.b64encode(bytes(32)).decode()
SIG = base64.b64encode(bytes(64)).decode()
SECRETS = {name: "x" for name in ("MACOS_CERTIFICATE_P12", "MACOS_CERTIFICATE_PASSWORD", "APPLE_TEAM_ID",
                                  "APPLE_API_KEY_P8", "APPLE_API_KEY_ID",
                                  "SPARKLE_PRIVATE_KEY")}
SECRETS["SPARKLE_PUBLIC_KEY"] = KEY


def config(**env):
    c = lb.Config(environ=env, local=False)
    c.xcconfig = {}
    return c


class ConfigTests(unittest.TestCase):
    def test_defaults(self):
        c = config()
        self.assertEqual(c.feed_url("release"),
                         "https://github.com/cawd/lipsync/releases/latest/download/appcast.xml")
        self.assertEqual(c.feed_url("lab"),
                         "https://github.com/cawd/lipsync/releases/download/lab/appcast.xml")
        self.assertEqual(c.bundle_id("lab"), c.bundle_id("release") + ".lab")

    def test_overrides(self):
        c = config(LIPSYNC_BUNDLE_ID_PREFIX="com.me")
        self.assertEqual(c.bundle_id("release"), "com.me.lipsync.viewer")

    def test_local_prefix_only_affects_lab(self):
        c = config()
        c.xcconfig = {"BUNDLE_ID_PREFIX": "com.local"}
        self.assertEqual(c.bundle_id("lab"), "com.local.lipsync.viewer.lab")
        self.assertFalse(c.bundle_id("release").startswith("com.local"))

    def test_app_store_url(self):
        store, beta = "https://apps.apple.com/us/app/lipsync/id123", "https://testflight.apple.com/join/AbC123"
        c = config(LIPSYNC_APP_STORE_URL=store)
        self.assertEqual(c.app_store_url("release"), store)
        self.assertEqual(c.app_store_url("lab"), "")
        self.assertEqual(config(LIPSYNC_LAB_APP_STORE_URL=beta).app_store_url("lab"), beta)
        for bad in ("http://apps.apple.com/app/id1", "https://example.com/app/id1", "https://apps.apple.com/",
                    "https://apps.apple.com.evil.io/id1", "https://testflight.apple.com/other"):
            with self.assertRaises(lb.Failure):
                config(LIPSYNC_APP_STORE_URL=bad).app_store_url("release")

    def test_rejects_bad_values(self):
        for env, call in (({"SPARKLE_PUBLIC_KEY": "nope"}, lambda c: c.public_key("release")),
                          ({"LIPSYNC_RELEASE_FEED_URL": "http://example.com/a"}, lambda c: c.feed_url("release"))):
            with self.assertRaises(lb.Failure):
                call(config(**env))
        for bad in ("1.0", "v1.2", "1.2.3-beta", "01.2.3", ""):
            with self.assertRaises(lb.Failure):
                lb.parse_version(bad)
        self.assertEqual(lb.parse_version("v1.2.3"), "1.2.3")


class StampTests(unittest.TestCase):
    def test_without_key_updates_stay_off(self):
        info = lb.stamp({"SUFeedURL": "old", "SUEnableAutomaticChecks": True}, "lab", "a.b.lab", "1.0.0", "5",
                        feed="https://x/y", dev_models="/m")
        self.assertNotIn("SUFeedURL", info)
        self.assertNotIn("SUPublicEDKey", info)
        self.assertTrue(info["SUEnableAutomaticChecks"])
        self.assertEqual((info["LipSyncChannel"], info["CFBundleName"], info["LipSyncDevModels"]),
                         ("lab", "LipSync Lab", "/m"))

    def test_release(self):
        info = lb.stamp({"LipSyncClipURL": "https://x"}, "release", "a.b", "1.2.3", "9",
                        feed="https://x/y", key=KEY, dev_models="/m")
        self.assertEqual(info["SUPublicEDKey"], KEY)
        self.assertEqual(info["CFBundleVersion"], "9")
        self.assertNotIn("LipSyncClipURL", info)
        self.assertNotIn("LipSyncDevModels", info)

    def test_default_version(self):
        for tags, configured, want in (("", "1.0.1", "1.0.1"), ("v1.0.0", "1.0.1", "1.0.1"),
                                       ("v1.10.0 v1.9.0", "1.9.0", "1.10.0")):
            with mock.patch.object(lb, "run", return_value=mock.Mock(stdout=tags)):
                self.assertEqual(lb.default_version(config(LIPSYNC_VERSION=configured)), want)

    def test_app_store_url(self):
        url = "https://apps.apple.com/app/id1"
        self.assertEqual(lb.stamp({}, "release", "a.b", "1.0.0", "1", app_store=url)["LipSyncAppStoreURL"], url)
        self.assertNotIn("LipSyncAppStoreURL", lb.stamp({"LipSyncAppStoreURL": url}, "lab", "a.b", "1.0.0", "1"))

    def test_release_refuses_clip_preview(self):
        with self.assertRaises(lb.Failure):
            lb.check_flags("release", ["LIPSYNC_CLIP_PREVIEW"])
        with mock.patch.dict(os.environ, {"LIPSYNC_CLIP_URL": "https://x"}), self.assertRaises(lb.Failure):
            lb.check_flags("release", [])
        lb.check_flags("lab", ["LIPSYNC_CLIP_PREVIEW"])


def macho(path, kind=lb.MH_EXECUTE):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"\xcf\xfa\xed\xfe" + bytes(8) + struct.pack("<I", kind) + bytes(16))


def bundle(path, name):
    macho(path / "Contents/MacOS" / name)
    (path / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": name}))


class SigningTests(unittest.TestCase):
    def test_inside_out(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp).resolve() / "A.app"
            bundle(app, "A")
            fw = app / "Contents/Frameworks/S.framework"
            b = fw / "Versions/B"
            macho(b / "S", lb.MH_DYLIB)
            (b / "Resources").mkdir()
            (b / "Resources/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "S"}))
            (fw / "Versions/Current").symlink_to("B")
            (fw / "S").symlink_to("Versions/Current/S")
            macho(b / "Autoupdate")
            bundle(b / "Updater.app", "Updater")
            macho(app / "Contents/Resources/x.so", lb.MH_BUNDLE)
            (app / "Contents/Resources/C.class").write_bytes(b"\xca\xfe\xba\xbe\x00\x00\x00\x34" + bytes(30))
            binaries, bundles = lb.signing_plan(app)
            self.assertEqual(sorted(p.name for p in binaries), ["Autoupdate", "x.so"])
            self.assertEqual([p.name for p in bundles], ["Updater.app", "S.framework"])

    def test_developer_id_respects_team(self):
        ids = [("A" * 40, "Developer ID Application: Other (OTHERTEAM1)")]
        with mock.patch.object(lb, "identities", return_value=ids):
            with self.assertRaises(lb.Failure):
                lb.choose_identity(config(APPLE_TEAM_ID="MYTEAM0001"), "developer-id")
            self.assertEqual(lb.choose_identity(config(APPLE_TEAM_ID="OTHERTEAM1"), "developer-id"), ids[0])
            with self.assertRaises(lb.Failure):
                lb.choose_identity(config(), "developer-id", "-")
            with self.assertRaisesRegex(lb.Failure, "APPLE_TEAM_ID"):
                lb.choose_identity(config(), "developer-id")

    def test_load_commands(self):
        text = ("Load command 1\n cmd LC_ID_DYLIB\n name /own (offset 24)\n"
                "Load command 2\n cmd LC_LOAD_DYLIB\n name /usr/lib/libz.1.dylib (offset 24)\n"
                "Load command 3\n cmd LC_BUILD_VERSION\n minos 15.0\n")
        self.assertEqual(lb.load_commands(text), (["/usr/lib/libz.1.dylib"], (15, 0)))

    def test_engine_files(self):
        names = {str(p) for p in lb.engine_files()}
        self.assertTrue({"runner.py", *lb.SETUP_FILES[:4]} <= names)
        self.assertFalse(any(n.startswith(("test_", "models/", ".venv")) for n in names))

    def test_distributable_needs_sparkle_and_setup(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp)
            with self.assertRaisesRegex(lb.Failure, "Sparkle"):
                lb.check_distributable(app)
            (app / "Contents/Frameworks/Sparkle.framework").mkdir(parents=True)
            with self.assertRaisesRegex(lb.Failure, "models.json"):
                lb.check_distributable(app)
            for name in lb.SETUP_FILES:
                path = app / "Contents/Resources/Engine" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            with self.assertRaisesRegex(lb.Failure, "SUVerifyUpdateBeforeExtraction"):
                lb.check_distributable(app)
            info = lb.read_plist(lb.ROOT / "Config/Mac-Info.plist")
            lb.write_plist(app / "Contents/Info.plist", info)
            lb.check_distributable(app)

    @unittest.skipUnless(os.path.exists("/usr/bin/aa"), "needs Apple Archive")
    def test_update_archive_round_trip(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            app = root / "LipSync Lab.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir()
            shutil.copy("/usr/bin/true", app / "Contents/MacOS/LipSync")
            lb.write_plist(app / "Contents/Info.plist", {
                "CFBundleIdentifier": "dev.lipsync.archivetest", "CFBundleExecutable": "LipSync",
                "CFBundlePackageType": "APPL"})
            (app / "Contents/Resources/.hidden").write_text("x")
            (app / "Contents/Resources/link").symlink_to(".hidden")
            subprocess.run(["codesign", "--force", "--sign", "-", app], check=True, capture_output=True)
            archive = root / "update.aar"
            with mock.patch.object(lb, "BUILD", root):
                lb.make_update_archive(app, archive)
                out = root / "out"
                out.mkdir()
                subprocess.run(["/usr/bin/aa", "extract", "-d", out, "-i", archive], check=True)
                self.assertEqual(os.readlink(out / "LipSync Lab.app/Contents/Resources/link"), ".hidden")
                (app / "Contents/Resources/.hidden").write_text("tampered")
                with self.assertRaises(lb.Failure):
                    lb.make_update_archive(app, archive)


class AppcastTests(unittest.TestCase):
    def test_appcast(self):
        xml = lb.appcast("LipSync", "1.2.3", "42", "https://x/a.zip?a=1&b=2", 100, SIG, "15.0", notes="A & B")
        item = ET.fromstring(xml).find("channel/item")
        self.assertEqual(item.findtext(f"{{{lb.SPARKLE_NS}}}shortVersionString"), "1.2.3")
        self.assertEqual(item.find("enclosure").get(f"{{{lb.SPARKLE_NS}}}edSignature"), SIG)
        self.assertIn("sparkle:edSignature=", xml)
        self.assertEqual(publish.newest_build(xml), 42)


class PreflightTests(unittest.TestCase):
    def test_missing(self):
        self.assertEqual(preflight.missing("release", SECRETS), [])
        self.assertIn("MACOS_CERTIFICATE_P12", preflight.missing("release", {}))
        self.assertEqual(preflight.missing("lab", {**SECRETS, "SPARKLE_LAB_PUBLIC_KEY": KEY}),
                         ["SPARKLE_LAB_PRIVATE_KEY"])

    def test_exit_codes(self):
        with mock.patch.dict(os.environ, {}, clear=True), redirect_stdout(io.StringIO()):
            self.assertEqual(preflight.main(["release"]), 1)
            self.assertEqual(preflight.main(["lab", "--soft"]), 0)


class PublishTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.calls, self.existing, self.previous = [], [], 0

    def make(self, channel="release", notarized=True):
        dist = self.folder / "dist"
        dist.mkdir(exist_ok=True)
        (dist / "a.zip").write_bytes(b"zip")
        (dist / "appcast.xml").write_text(lb.appcast("L", "1.2.3", "42", "https://x/a.zip", 3, SIG, "15.0"))
        (dist / "SHA256SUMS").write_text("".join(f"{lb.sha256(dist / n)}  {n}\n" for n in ("a.zip", "appcast.xml")))
        (self.folder / "release.json").write_text(json.dumps({
            "channel": channel, "version": "1.2.3", "build": "42", "repo": "o/r",
            "tag": "lab" if channel == "lab" else "v1.2.3", "notarized": notarized, "notes": "",
            "files": ["a.zip", "appcast.xml", "SHA256SUMS"]}))

    def gh(self, *args, check=True):
        args = [str(a) for a in args]
        self.calls.append(args)
        out, code, err = "", 0, ""
        if args[:2] == ["repo", "view"]:
            out = json.dumps({"visibility": "PUBLIC", "viewerPermission": "ADMIN"})
        elif "--paginate" in args:
            out = "\n".join(json.dumps(r) for r in self.existing)
        elif args[1].endswith("/latest"):
            stable = [r for r in self.existing if not r["draft"] and not r["prerelease"]]
            out, code, err = (stable[0]["tag_name"], 0, "") if stable else ("", 1, "HTTP 404")
        elif args[:2] == ["release", "download"]:
            (Path(args[-1]) / "appcast.xml").write_text(
                lb.appcast("L", "1.0.0", str(self.previous), "https://x", 1, SIG, "15.0"))
        elif args[:2] == ["release", "view"]:
            out = "\n".join(f"LipSync-Lab-1.0.0-{n}.zip" for n in (1, 2, 3, 42))
        return subprocess.CompletedProcess(args, code, out, err)

    def upload(self):
        with mock.patch.object(publish, "gh", self.gh), redirect_stdout(io.StringIO()), \
                mock.patch.dict(os.environ, {"GITHUB_ACTIONS": ""}):
            publish.upload(self.folder)
        return [c for c in self.calls if c[0] == "release" and c[1] in ("create", "edit", "upload", "delete-asset")]

    def test_release_publishes_all_assets_at_once(self):
        self.make()
        (create,) = self.upload()
        self.assertIn("--latest", create)
        self.assertTrue(create[-2].endswith("appcast.xml"))

    def test_release_refusals(self):
        self.make(notarized=False)
        with self.assertRaises(lb.Failure):
            self.upload()
        self.make()
        for tag in ("v1.2.3", "v1.10.0"):
            self.existing = [{"id": 1, "tag_name": tag, "draft": False, "prerelease": False}]
            with self.assertRaises(lb.Failure):
                self.upload()
        self.existing = [{"id": 1, "tag_name": "v1.0.0", "draft": False, "prerelease": False}]
        self.previous = 42
        with self.assertRaises(lb.Failure):
            self.upload()
        (self.folder / "dist/a.zip").write_bytes(b"tampered")
        with self.assertRaises(lb.Failure):
            publish.load(self.folder)

    def test_lab(self):
        self.make("lab")
        create, first, second, edit, delete = self.upload()
        self.assertIn("--prerelease", create)
        self.assertIn("--latest=false", edit)
        self.assertTrue(second[-1].endswith("appcast.xml"))
        self.assertFalse(any(a.endswith("appcast.xml") for a in first))
        self.assertEqual(delete[3], "LipSync-Lab-1.0.0-1.zip")

    def test_actions_token_publishes_only_here(self):
        def gh(*args, check=True):
            if args[:2] == ("repo", "view"):
                return subprocess.CompletedProcess(args, 0, '{"visibility": "PUBLIC", "viewerPermission": ""}', "")
            return self.gh(*args, check=check)
        with mock.patch.object(publish, "gh", gh), \
                mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "o/r"}):
            self.assertEqual(publish.check("o/r", "release", "v1.0.0"), (None, 0))
            with self.assertRaises(lb.Failure):
                publish.check("o/r", "lab", "v1.0.0")
            with self.assertRaises(lb.Failure):
                publish.check("other/r", "release", "v1.0.0")
            os.environ["GITHUB_ACTIONS"] = ""
            with self.assertRaises(lb.Failure):
                publish.check("o/r", "release", "v1.0.0")

    def test_ota_releases_are_ignored(self):
        self.make()
        self.existing = [{"id": 1, "tag_name": "ota-release", "draft": False, "prerelease": True},
                         {"id": 2, "tag_name": "ota-lab", "draft": False, "prerelease": False}]
        (create,) = self.upload()
        self.assertEqual(create[2], "v1.2.3")
        self.assertFalse(any(c[:2] == ["release", "download"] for c in self.calls))
        self.existing.append({"id": 3, "tag_name": "v1.0.0", "draft": False, "prerelease": False})
        self.previous = 42
        with self.assertRaises(lb.Failure):
            self.upload()
        self.assertIn(["release", "download", "v1.0.0"], [c[:3] for c in self.calls])
        self.calls.clear()
        self.existing = [{"id": 4, "tag_name": "lab", "draft": False, "prerelease": False}, self.existing[-1]]
        with self.assertRaises(lb.Failure):
            self.upload()
        self.assertEqual([c[2] for c in self.calls if c[:2] == ["release", "download"]], ["v1.0.0"])
        with mock.patch.object(publish, "gh", self.gh), self.assertRaises(lb.Failure):
            publish.check("o/r", "lab", "ota-lab")
        with self.assertRaises(lb.Failure):
            lb.parse_version("ota-v1.2.3")


class StaleAssetTests(unittest.TestCase):
    def test_both_archive_formats_age_out(self):
        names = ["LipSync-Lab-1.0.0-1.zip", "LipSync-Lab-1.0.0-2.aar", "LipSync-Lab-1.0.0-3.aar",
                 "LipSync-Lab-1.0.0-4.aar", "LipSync-Lab.dmg"]
        self.assertEqual(publish.stale_lab_assets(names), names[:1])
        self.assertEqual(publish.stale_lab_assets(names, keep=2), [names[1], names[0]])


class CliTests(unittest.TestCase):
    def test_release_without_credentials_fails_clearly(self):
        err = io.StringIO()
        with mock.patch.dict(os.environ, {}, clear=True), redirect_stderr(err):
            self.assertEqual(lb.main(["release", "--version", "1.0.0"]), 1)
        self.assertIn("SPARKLE", err.getvalue())


if __name__ == "__main__":
    unittest.main()
