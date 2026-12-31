"""Exercise the temporary QR locally, without launching a device process."""
import http.client
import ipaddress
import os
import queue
import select
import subprocess
import threading
import unittest
from unittest.mock import patch
from pathlib import Path
import plistlib
from tempfile import TemporaryDirectory, TemporaryFile
from urllib.parse import urlsplit

from ClipPreview import launch, preview, serve, target, MissingClip


class PreviewTests(unittest.TestCase):
    @patch("ClipPreview.query")
    @patch("ClipPreview.subprocess.run")
    def test_fresh_phone(self, run, query):
        phone = {"identifier": "test-phone", "hardwareProperties": {"deviceType": "iPhone"},
                 "connectionProperties": {"transportType": "localNetwork", "pairingState": "paired"}}
        apps = []
        devices = [phone]
        query.side_effect = lambda *args: {"devices": devices} if args[0] == "list" else {"apps": apps}
        bundle = "test.lipsync.capture.Clip"
        with TemporaryDirectory() as directory:
            path = Path(directory) / "LipSync Clip.app"
            path.mkdir()
            (path / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle, "NSAppClip": {}}))
            options = dict(install_device="test-phone", clip_path=str(path))
            with self.assertRaises(MissingClip):
                target()
            with self.assertRaises(SystemExit):
                target(install_device="other-phone", clip_path=str(path))
            devices.insert(0, dict(phone, identifier="other-phone"))
            with self.assertRaises(SystemExit):
                target()
            apps.append({"bundleIdentifier": "test.lipsync.capture"})
            with self.assertRaises(MissingClip):
                target(**options)
            apps.clear()
            run.assert_not_called()
            self.assertEqual(target(**options), ("test-phone", bundle))
            verify, install = run.call_args_list
            self.assertIn("--verify", verify.args[0])
            self.assertEqual(install.args[0][1:6], ["devicectl", "device", "install", "app", "--device"])
            self.assertEqual(install.args[0][6], "test-phone")
            self.assertEqual(install.args[0][-1], str(path.resolve()))
            apps.append({"bundleIdentifier": bundle, "builtByDeveloper": True, "appClip": True})
            run.reset_mock()
            self.assertEqual(target(**options), ("test-phone", bundle))
            apps[0]["bundleIdentifier"] = "other.lipsync.capture.Clip"
            with self.assertRaises(MissingClip):
                target(**options)
            run.assert_not_called()

    def test_single_use(self):
        ready = queue.Queue()
        calls = []

        def launch():
            calls.append(True)
            if len(calls) == 1:
                raise subprocess.CalledProcessError(1, "devicectl")

        loopback = ipaddress.IPv4Interface("127.0.0.1/32")
        def run():
            ready.put(serve(loopback, launch, ready.put, 10))
        server = threading.Thread(target=run, daemon=True)
        server.start()
        url = urlsplit(ready.get(timeout=3))
        origin = f"http://{url.netloc}"

        def request(path, body=None, source=origin):
            client = http.client.HTTPConnection(url.netloc, timeout=2)
            try:
                client.request("GET" if body is None else "POST", path, body,
                               {"Origin": source, "X-Forwarded-For": "192.168.1.9"})
                response = client.getresponse()
                return response.status, response.read()
            finally:
                client.close()

        status, card = request("/")
        self.assertEqual(status, 200)
        self.assertNotIn(url.fragment.encode(), card)
        self.assertIn(b"<button>Open</button>", card)
        self.assertEqual(request("/open")[0], 404)
        self.assertEqual(request("/open", url.fragment, "https://example.org")[0], 403)
        self.assertEqual(request("/open", "x" * len(url.fragment))[0], 403)
        self.assertFalse(calls)
        self.assertEqual(request("/open", url.fragment)[0], 503)
        self.assertEqual(request("/open", url.fragment)[0], 204)
        server.join(timeout=2)
        self.assertFalse(server.is_alive())
        self.assertEqual(ready.get(timeout=1), "127.0.0.1")
        with self.assertRaises(ConnectionError):
            request("/open", url.fragment)
        self.assertEqual(len(calls), 2)

    @patch("ClipPreview.subprocess.run")
    @patch.dict(os.environ, {"DEVICECTL_CHILD_LIPSYNC_SETUP_KEY": "stale"})
    def test_launch_options(self, run):
        launch("phone", "bundle", mac="192.168.1.20", port=53289)
        args = run.call_args.args[0]
        self.assertIn("--terminate-existing", args)
        environment = run.call_args.kwargs["env"]
        self.assertEqual(environment["DEVICECTL_CHILD_LIPSYNC_PREVIEW_MAC"], "192.168.1.20")
        self.assertEqual(environment["DEVICECTL_CHILD_LIPSYNC_PREVIEW_PORT"], "53289")
        self.assertFalse("DEVICECTL_CHILD_LIPSYNC_SETUP_KEY" in environment)
        launch("phone", "bundle")
        args = run.call_args.args[0]
        self.assertNotIn("--terminate-existing", args)
        self.assertNotIn("--environment-variables", args)
        self.assertFalse(any(name.startswith("DEVICECTL_CHILD_") for name in run.call_args.kwargs["env"]))
        launch("phone", "bundle", usb=True)
        self.assertEqual(run.call_args.kwargs["env"]["DEVICECTL_CHILD_LIPSYNC_PREVIEW_USB"], "1")
        self.assertFalse("DEVICECTL_CHILD_LIPSYNC_SETUP_KEY" in run.call_args.kwargs["env"])

    @patch("ClipPreview.target", return_value=("phone", "bundle"))
    @patch("ClipPreview.subprocess.run")
    def test_setup_key_is_private(self, run, _target):
        lan = ipaddress.IPv4Interface("127.0.0.1/32")
        with TemporaryFile(mode="w+") as invalid:
            with self.assertRaises(SystemExit):
                preview(lan, invalid, setup_key=True)
            self.assertEqual(invalid.tell(), 0)
        run.side_effect = [subprocess.CalledProcessError(1, "devicectl"), None]
        read_fd, write_fd = os.pipe()
        with os.fdopen(read_fd) as reader, os.fdopen(write_fd, "w") as writer:
            thread = threading.Thread(target=preview, args=(lan, writer), kwargs={"setup_key": True}, daemon=True)
            thread.start()
            self.assertTrue(select.select([reader], [], [], 3)[0])
            url = urlsplit(reader.readline().strip())
            origin = f"http://{url.netloc}"
            self.assertFalse(run.called)
            for status in (503, 204):
                client = http.client.HTTPConnection(url.netloc, timeout=2)
                client.request("POST", "/open", url.fragment, {"Origin": origin})
                response = client.getresponse()
                self.assertEqual(response.status, status)
                self.assertEqual(response.read(), b"")
                client.close()
            thread.join(timeout=3)
            self.assertFalse(thread.is_alive())
            writer.close()
            result = reader.read().split()
        self.assertEqual(len(result), 4)
        self.assertEqual(result[:2], ["opened", "127.0.0.1"])
        first, second = run.call_args_list
        key = "DEVICECTL_CHILD_LIPSYNC_SETUP_KEY"
        self.assertEqual(len(bytes.fromhex(result[3])), 32)
        self.assertTrue(result[3] == second.kwargs["env"][key] != first.kwargs["env"][key])
        self.assertFalse(any(result[3] in arg for arg in second.args[0]))
        self.assertFalse(result[3] in url.geturl())
        self.assertEqual(second.kwargs["env"]["DEVICECTL_CHILD_LIPSYNC_PREVIEW_PORT"], result[2])
        self.assertEqual(second.kwargs["stderr"], subprocess.DEVNULL)

    def test_expiry(self):
        def unexpected():
            self.fail("Expired preview opened")
        self.assertFalse(serve(ipaddress.IPv4Interface("127.0.0.1/32"), unexpected, lambda url: None, 0))


if __name__ == "__main__":
    unittest.main()
