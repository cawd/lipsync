"""Loopback file server for Tools/test-model-setup.sh. Prints its port."""

import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import sys
import threading
import time

FILES = {name: hashlib.shake_256(name.encode()).digest(size) for name, size in
         [("source.pt", 300_000), ("a.safetensors", 600_000), ("config.json", 2_000)]}
state = {"mode": "ok", "log": [], "faults": 0}
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send(self, code, body=b"", headers=(), length=None):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body) if length is None else length))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.lstrip("/")
        if path.startswith("mode/"):
            with lock:
                state.update(mode=path[5:], log=[], faults=0)
            return self.send(200)
        if path == "log":
            return self.send(200, json.dumps(state["log"]).encode())
        if path.startswith("redirect/"):
            return self.send(302, headers=[("Location", "/" + path[9:])])
        body = FILES[path]
        header = self.headers.get("Range")
        start = int(header[6:-1]) if header else 0
        with lock:
            mode = state["mode"]
            state["log"].append(f"{path}@{start}")
            state["faults"] += 1
            first = state["faults"] == 1
        if mode == "missing":
            return self.send(404)
        if mode == "down" or (mode == "busy" and first):
            return self.send(503)
        if mode == "norange":
            start = 0
        if mode == "corrupt" or (mode == "corrupt-once" and first):
            body = bytes([body[0] ^ 1]) + body[1:]
        rest = body[start:]
        code, headers = 200, []
        if start:
            code, headers = 206, [("Content-Range", f"bytes {start}-{len(body) - 1}/{len(body)}")]
        if mode == "drop" and first:
            self.send(code, rest[:100_000], headers, length=len(rest))
            self.wfile.flush()
            self.close_connection = True
            return
        if mode == "slow":
            self.send(code, rest[:100_000], headers, length=len(rest))
            self.wfile.flush()
            time.sleep(5)
            self.close_connection = True
            return
        self.send(code, rest, headers)


if __name__ == "__main__":
    for name, body in FILES.items():
        with open(f"{sys.argv[1]}/{name}", "wb") as out:
            out.write(body)
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    print(server.server_address[1], flush=True)
    server.serve_forever()
