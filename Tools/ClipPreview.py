"""Local Xcode helper. Only --qr starts a temporary listener on the private LAN."""
import http.server
import ipaddress
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time

def query(*args):
    output = subprocess.check_output(
        ["/usr/bin/xcrun", "devicectl", *args, "--quiet", "--timeout", "15", "--json-output", "-"]
    )
    return json.loads(output)["result"]

def target():
    connected, wireless = [], []
    for device in query("list", "devices")["devices"]:
        link = device["connectionProperties"]
        if device["hardwareProperties"]["deviceType"] != "iPhone" or link.get("pairingState") != "paired":
            continue
        if link.get("transportType") == "wired" or (link.get("transportType") == "localNetwork"
                                                     and link.get("tunnelState") == "connected"):
            connected.append(device["identifier"])
        elif link.get("transportType") == "localNetwork":
            wireless.append(device["identifier"])
    # A sleeping paired phone may need the app query to reconnect Xcode.
    phones = connected or wireless
    if len(phones) != 1:
        sys.exit("Connect one unlocked development iPhone to Xcode over USB or Wi-Fi.")
    apps = query("device", "info", "apps", "--device", phones[0], "--include-app-clips")["apps"]
    clips = [a["bundleIdentifier"] for a in apps if a.get("appClip") and a.get("builtByDeveloper")
             and a["bundleIdentifier"].endswith(".lipsync.capture.Clip")]
    if len(clips) != 1:
        sys.exit("Run the LipSync Clip scheme in Xcode to cache the development Clip.")
    return phones[0], clips[0]

def launch(phone, clip, *, mac=None, port=None, usb=False):
    environment = {}
    options = []
    if mac is not None:
        # A suspended Clip retains the last scan's launch environment. Start
        # fresh only on explicit Open while the Mac is on the pairing screen.
        options.append("--terminate-existing")
        environment.update(_XCAppClipURL="https://lipsync.example.com",
                           LIPSYNC_PREVIEW_MAC=str(mac), LIPSYNC_PREVIEW_PORT=str(port))
    elif usb:
        environment.update(_XCAppClipURL="https://lipsync.example.com", LIPSYNC_PREVIEW_USB="1")
    if environment:
        options.extend(["--environment-variables", json.dumps(environment)])
    subprocess.run(["/usr/bin/xcrun", "devicectl", "device", "process", "launch", "--device", phone,
                    "--activate", "--timeout", "20", *options, clip],
                   stdout=subprocess.DEVNULL, check=True)

def network():
    for interface in ("en0", "en1"):
        def ipconfig(*args):
            return subprocess.run(["/usr/sbin/ipconfig", *args], capture_output=True, text=True).stdout.strip()
        address = ipconfig("getifaddr", interface)
        mask = ipconfig("getoption", interface, "subnet_mask")
        if address and mask:
            lan = ipaddress.IPv4Interface((address, mask))
            if any(lan.network.subnet_of(ipaddress.ip_network(net))
                   for net in ("192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12")):
                return lan
    sys.exit("Join the same private Wi-Fi network as your iPhone.")

PAGE = b"""<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
<title>LipSync</title>
<style>
:root{color-scheme:light dark;font:17px -apple-system,system-ui;text-align:center}
body{margin:0;display:grid;place-items:center;height:100svh}
svg{width:84px;height:84px;background:#0b0c1b;border-radius:23%;margin-bottom:16px}
h1{font-size:28px;letter-spacing:-.7px;margin:0}
p{font-size:15px;opacity:.68;margin:10px auto 24px}
button{font:inherit;font-weight:600;background:CanvasText;color:Canvas;border:0;border-radius:32px;padding:13px 44px}
</style>
<main><!--icon--><h1>LipSync</h1><p>Connect to Mac</p><button>Open</button></main>
<script>
const button=document.querySelector("button"), note=document.querySelector("p");
const token=location.hash.slice(1);
history.replaceState(null,"","/");
button.onclick=async()=>{
  button.disabled=true;
  note.textContent="Opening LipSync...";
  try {
    const response=await fetch("/open",{method:"POST",body:token});
    if(response.ok){note.textContent="Continue in LipSync.";button.hidden=true;return;}
    if(response.status===409){note.textContent="Unlock your iPhone and try again.";button.disabled=false;return;}
  } catch {}
  note.textContent="Scan the code on your Mac again.";
  button.hidden=true;
};
</script>"""

def serve(lan, open_clip, ready, lifetime=900):
    icon = Path(__file__).resolve().parents[1] / "Shared/LipSync.icon/Assets/Swarm.svg"
    page = PAGE.replace(b"<!--icon-->", icon.read_bytes())
    token = secrets.token_urlsafe(18)
    deadline = time.monotonic() + lifetime
    parent = os.getppid()
    opened = None

    class Handler(http.server.BaseHTTPRequestHandler):
        timeout = 2

        def log_message(self, *args):
            pass

        def reply(self, status, data=b""):
            self.send_response(status)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Referrer-Policy", "same-origin")
            self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'")
            self.end_headers()
            self.wfile.write(data)

        def local(self):
            return (self.headers.get("Host") == host and ipaddress.ip_address(self.client_address[0]) in lan.network
                    and time.monotonic() < deadline and os.getppid() == parent)

        def do_GET(self):
            if self.local() and self.path == "/":
                self.reply(200, page)
            else:
                self.reply(404)

        def do_POST(self):
            nonlocal opened
            if (self.path != "/open" or self.headers.get("Origin") != origin
                    or self.headers.get("Content-Length") != str(len(token))
                    or not self.local() or not secrets.compare_digest(self.rfile.read(len(token)), token.encode())):
                self.reply(403)
                return
            try:
                open_clip()
            except (subprocess.CalledProcessError, SystemExit):
                self.reply(409)
                return
            # Trust only the socket address, never a header or URL parameter.
            opened = self.client_address[0]
            self.reply(204)

    # One request at a time, one successful launch. Neither the phone nor
    # executable is selectable from the network. GET previews never launch.
    with http.server.HTTPServer((str(lan.ip), 0), Handler) as server:
        host = "%s:%s" % server.server_address
        origin = "http://" + host
        server.timeout = 1
        ready(origin + "/#" + token)
        while not opened and os.getppid() == parent and time.monotonic() < deadline:
            server.handle_request()
    return opened

if __name__ == "__main__":
    if "--check" in sys.argv:
        target()
        print("The development LipSync Clip is available.")
    elif "--qr" in sys.argv:
        lan = network()
        port = 49152 + secrets.randbelow(16384)
        opened = serve(lan, lambda: launch(*target(), mac=lan.ip, port=port),
                       lambda url: print(url, flush=True))
        if opened:
            print("opened", opened, port, flush=True)
    else:
        launch(*target(), usb="--usb" in sys.argv)
