"""Exercise the temporary QR locally, without launching a device process."""
import http.client
import ipaddress
import queue
import subprocess
import threading
import unittest
from unittest.mock import patch
import json
from urllib.parse import urlsplit

from ClipPreview import launch, serve


class PreviewTests(unittest.TestCase):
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
        self.assertEqual(request("/open", url.fragment)[0], 409)
        self.assertEqual(request("/open", url.fragment)[0], 204)
        server.join(timeout=2)
        self.assertFalse(server.is_alive())
        self.assertEqual(ready.get(timeout=1), "127.0.0.1")
        with self.assertRaises(ConnectionError):
            request("/open", url.fragment)
        self.assertEqual(len(calls), 2)

    @patch("ClipPreview.subprocess.run")
    def test_launch_options(self, run):
        launch("phone", "bundle", mac="192.168.1.20", port=53289)
        args = run.call_args.args[0]
        self.assertIn("--terminate-existing", args)
        environment = json.loads(args[-2])
        self.assertEqual(environment["LIPSYNC_PREVIEW_MAC"], "192.168.1.20")
        self.assertEqual(environment["LIPSYNC_PREVIEW_PORT"], "53289")
        launch("phone", "bundle")
        args = run.call_args.args[0]
        self.assertNotIn("--terminate-existing", args)
        self.assertNotIn("--environment-variables", args)
        launch("phone", "bundle", usb=True)
        self.assertEqual(json.loads(run.call_args.args[0][-2])["LIPSYNC_PREVIEW_USB"], "1")

    def test_expiry(self):
        def unexpected():
            self.fail("Expired preview opened")
        self.assertFalse(serve(ipaddress.IPv4Interface("127.0.0.1/32"), unexpected, lambda url: None, 0))


if __name__ == "__main__":
    unittest.main()
