#!/bin/bash
# Launch the real iOS app in Simulator with the upstream mouth example.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
if [[ ! -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]]; then
    echo 'Install full Xcode with the iOS Simulator runtime first.' >&2
    exit 1
fi
if [[ ! -f server/vendor/auto_avsr/doc/cropped.gif ]]; then
    echo 'Run ./scripts/setup-model.sh first.' >&2
    exit 1
fi
case "${1:-}" in
    --mac) useMac=1 ;;
    "") useMac=0 ;;
    *) echo "Usage: scripts/run-simulator.sh [--mac]" >&2; exit 2 ;;
esac
python=server/.venv/bin/python
if [[ $useMac == 1 ]]; then
export LIPSYNC_HOST=${LIPSYNC_HOST:-$(tailscale ip -4)}
"$python" - <<'PY'
import httpx, os
from pathlib import Path
token = os.getenv("LIPSYNC_TOKEN") or Path("server/data/server-token").read_text().strip()
try:
    r = httpx.get(f'http://{os.environ["LIPSYNC_HOST"]}:8765/health', headers={"Authorization":"Bearer "+token}, trust_env=False)
    r.raise_for_status()
    if r.json()['mock']:
        raise SystemExit('Start the real visual model with ./scripts/serve.sh')
except httpx.HTTPError as e:
    raise SystemExit(f'Check ./scripts/serve.sh and server token. {e}')
PY
elif [[ ! -f server/models/tokens.json || ! -d server/models/LipReader.mlpackage || ! -d server/models/LipRanker.mlpackage ]]; then
    echo 'Run ./scripts/export-iphone.sh to prepare your on-device models.' >&2
    exit 1
fi
device=${LIPSYNC_SIMULATOR:-$(xcrun simctl list devices available --json | "$python" -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
choices = [(d["state"] == "Booted", tuple(map(int, runtime.split("iOS-")[-1].split("-"))), -i, d["udid"])
           for runtime, group in devices.items() if "iOS-" in runtime
           for i, d in enumerate(group) if d["name"].startswith("iPhone")]
if not choices: sys.exit("Install an iOS Simulator runtime with xcodebuild -downloadPlatform iOS.")
print(max(choices)[-1])')}
xcodegen generate
xcrun simctl bootstatus "$device" -b
if [[ -d "$DEVELOPER_DIR/../Applications/DeviceHub.app" ]]; then
    # Xcode 27 replaced Simulator.app with Device Hub. Open after boot.
    open -a "$DEVELOPER_DIR/../Applications/DeviceHub.app" "devices://device/open?id=$device"
else
    open "$DEVELOPER_DIR/Applications/Simulator.app" --args -CurrentDeviceUDID "$device"
fi
xcodebuild -project LipSync.xcodeproj -scheme LipSyncApp -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$PWD/DerivedData" -quiet build
app="$PWD/DerivedData/Build/Products/Debug-iphonesimulator/LipSyncApp.app"
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
xcrun simctl install "$device" "$app"
documents="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents"
mkdir -p "$documents"
cp server/vendor/auto_avsr/doc/cropped.gif "$documents/sample.gif"
if [[ $useMac == 1 ]]; then
umask 077
"$python" - "$documents" <<'PY'
import os, sys, json
from pathlib import Path
token = os.getenv('LIPSYNC_TOKEN') or Path('server/data/server-token').read_text().strip()
config = dict(address=f'http://{os.environ["LIPSYNC_HOST"]}:8765', token=token)
(Path(sys.argv[1]) / 'test-server.json').write_text(json.dumps(config))
PY
fi
xcrun simctl launch --terminate-running-process "$device" "$bundle" -LipSyncSample -LipSyncTestMac "$useMac"
