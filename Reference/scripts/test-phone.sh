#!/bin/bash
# A private, camera-only alternative to the native app. The model must be running.
set -euo pipefail
cd "$(dirname "$0")/.."
export LIPSYNC_HOST=${LIPSYNC_HOST:-$(tailscale ip -4)}
assets=server/vendor/phone-test
mkdir -p "$assets"
if [[ ! -s "$assets/package/vision_bundle.mjs" ]]; then
    (cd "$assets" && tar -xzf "$(npm pack @mediapipe/tasks-vision@0.10.22-rc.20250304 --silent)")
fi
if [[ ! -s "$assets/face_landmarker.task" ]]; then
    curl -fsSL --retry 2 'https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task' \
        -o "$assets/face_landmarker.part"
    mv "$assets/face_landmarker.part" "$assets/face_landmarker.task"
fi
if ! launchctl list io.parkersmith.lipsync.phonetest >/dev/null 2>&1; then
    mkdir -p server/data
    launchctl submit -l io.parkersmith.lipsync.phonetest -o "$PWD/server/data/phone.log" \
        -e "$PWD/server/data/phone-error.log" -- /usr/bin/env LIPSYNC_HOST="$LIPSYNC_HOST" \
        "$PWD/server/.venv/bin/uvicorn" --app-dir "$PWD/server" phone_test:app --host 127.0.0.1 --port 8766 --no-access-log
fi
curl -fsS --retry-connrefused --retry 4 http://127.0.0.1:8766/camera.js -o /dev/null
if tailscale serve status --json | server/.venv/bin/python -c 'import json,sys;sys.exit("8766" in json.load(sys.stdin).get("TCP",{}))'; then
    tailscale serve --bg --https=8766 http://127.0.0.1:8766
else
    tailscale serve status
fi
