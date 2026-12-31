"""Local Xcode helper. Only --qr starts a temporary listener on the private LAN."""
import http.server
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import secrets
import stat
import subprocess
import sys
import time

class MissingClip(SystemExit):
    pass

def query(*args):
    output = subprocess.check_output(
        ["/usr/bin/xcrun", "devicectl", *args, "--quiet", "--timeout", "15", "--json-output", "-"]
    )
    return json.loads(output)["result"]

def target(*, install_device=None, clip_path=None):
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
    if install_device:
        if install_device not in connected + wireless:
            sys.exit("The selected development iPhone is unavailable.")
        phones = [install_device]
    else:
        phones = connected or wireless
    if len(phones) != 1:
        sys.exit("Connect one unlocked development iPhone to Xcode over Wi-Fi.")
    apps = query("device", "info", "apps", "--device", phones[0], "--include-app-clips")["apps"]
    clips = [a["bundleIdentifier"] for a in apps if a.get("appClip") and a.get("builtByDeveloper")
             and a["bundleIdentifier"].endswith(".lipsync.capture.Clip")]
    if install_device and clip_path:
        # Opt-in development run only. Neither the device nor the build
        # comes from the URL. Never replace the full app or a cached Clip.
        path = Path(clip_path).resolve(strict=True)
        with (path / "Info.plist").open("rb") as file:
            info = plistlib.load(file)
        bundle = info.get("CFBundleIdentifier", "")
        if (path.name != "LipSync Clip.app" or not bundle.endswith(".lipsync.capture.Clip")
                or not isinstance(info.get("NSAppClip"), dict)):
            raise MissingClip("Expected a LipSync development Clip.")
        if clips == [bundle]:
            return phones[0], bundle
        if clips or any(a.get("bundleIdentifier") in (bundle, bundle[:-5]) for a in apps):
            raise MissingClip("Expected an uninstalled LipSync development Clip.")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(path)],
                       stdout=subprocess.DEVNULL, check=True, timeout=10)
        subprocess.run(["/usr/bin/xcrun", "devicectl", "device", "install", "app",
                        "--device", phones[0], "--timeout", "75", str(path)],
                       stdout=subprocess.DEVNULL, check=True)
        return phones[0], bundle
    if len(clips) != 1:
        raise MissingClip("Run the LipSync Clip scheme in Xcode to cache the development Clip.")
    return phones[0], clips[0]

def launch(phone, clip, *, mac=None, port=None, usb=False, setup_key=None):
    # devicectl forwards DEVICECTL_CHILD_* to the launched process. Its
    # --environment-variables option would expose the values in argv.
    environment = {k: v for k, v in os.environ.items() if not k.startswith("DEVICECTL_CHILD_")}
    options = []
    if mac is not None:
        # A suspended Clip retains the last scan's launch environment. Start
        # fresh only on explicit Open while the Mac is on the pairing screen.
        options.append("--terminate-existing")
        environment.update(DEVICECTL_CHILD__XCAppClipURL="https://lipsync.example.com",
                           DEVICECTL_CHILD_LIPSYNC_PREVIEW_MAC=str(mac),
                           DEVICECTL_CHILD_LIPSYNC_PREVIEW_PORT=str(port))
        if setup_key is not None:
            environment["DEVICECTL_CHILD_LIPSYNC_SETUP_KEY"] = setup_key
    elif usb:
        environment.update(DEVICECTL_CHILD__XCAppClipURL="https://lipsync.example.com",
                           DEVICECTL_CHILD_LIPSYNC_PREVIEW_USB="1")
    subprocess.run(["/usr/bin/xcrun", "devicectl", "device", "process", "launch", "--device", phone,
                    "--activate", "--timeout", "20", *options, clip],
                   env=environment, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)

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

PAGE = rb"""<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>LipSync</title>
<style>
:root{color-scheme:light dark;font:17px -apple-system,system-ui;text-align:center}
body{margin:0;display:grid;place-items:center;height:100svh}
svg{width:84px;height:84px;background:#0b0c1b;border-radius:23%;margin-bottom:16px}
h1{font-size:28px;letter-spacing:-.7px;margin:0}
p{font-size:15px;opacity:.72;margin:10px auto 24px;max-width:18em;padding:0 20px;line-height:1.35}
button{font:inherit;font-weight:600;background:CanvasText;color:Canvas;border:0;border-radius:32px;min-width:148px;min-height:48px}
button:disabled{opacity:.55}
</style>
<main><!--icon--><h1>LipSync</h1><p role="status">Connect to your Mac</p><button>Open</button></main>
<script>
const button=document.querySelector("button"), note=document.querySelector("p");
const token=location.hash.slice(1);
history.replaceState(null,"","/");
function rescan(){
  note.textContent="Scan the code on your Mac again.";
  button.hidden=true;
}
if(!token)rescan();
button.onclick=async()=>{
  button.disabled=true;
  button.textContent="Opening\u2026";
  note.textContent="Keep this page open.";
  try {
    const response=await fetch("/open",{method:"POST",body:token});
    if(response.ok){note.textContent="Continue in LipSync.";button.hidden=true;return;}
    if(response.status===409)note.textContent="Check your iPhone connection in Xcode.";
    else if(response.status===422)note.textContent="Check the LipSync Clip build on your Mac.";
    else if(response.status===503)note.textContent="Your Mac couldn\u2019t open LipSync.";
    else return rescan();
    button.textContent="Try Again";
    button.disabled=false;
    return;
  } catch {}
  rescan();
};
</script></html>"""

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
            except (MissingClip, OSError, plistlib.InvalidFileException):
                self.reply(422)
                return
            except SystemExit:
                self.reply(409)
                return
            except subprocess.SubprocessError:
                self.reply(503)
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

def preview(lan, output, *, setup_key=False):
    if setup_key and not stat.S_ISFIFO(os.fstat(output.fileno()).st_mode):
        sys.exit("Launch this preview from LipSync on your Mac.")
    port = 49152 + secrets.randbelow(16384)
    key = None

    def open_from_scan():
        nonlocal key
        phone, clip = target(install_device=os.environ.get("LIPSYNC_PREVIEW_INSTALL_DEVICE"),
                             clip_path=os.environ.get("LIPSYNC_PREVIEW_CLIP"))
        # Grant each launch attempt an independent key. The HTTP request
        # carries only the invitation token, never this credential.
        attempt = secrets.token_bytes(32).hex() if setup_key else None
        launch(phone, clip, mac=lan.ip, port=port, setup_key=attempt)
        key = attempt

    opened = serve(lan, open_from_scan, lambda url: print(url, file=output, flush=True))
    if opened:
        fields = ["opened", opened, str(port)]
        if key is not None:
            fields.append(key)
        print(*fields, file=output, flush=True)

if __name__ == "__main__":
    if "--check" in sys.argv:
        target()
        print("The development LipSync Clip is available.")
    elif "--qr" in sys.argv:
        preview(network(), sys.stdout, setup_key="--setup-key" in sys.argv)
    else:
        launch(*target(), usb="--usb" in sys.argv)
