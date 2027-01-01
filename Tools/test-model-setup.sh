#!/bin/sh
# Checks first-run model download, resume, verification and reuse offline.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/lipsync-models-test.XXXXXXXX")
server=
trap 'if [ -n "$server" ]; then kill "$server" 2>/dev/null; wait "$server" 2>/dev/null || true; fi; rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" -module-cache-path "$work/cache" \
    Mac/Models/ModelDownload.swift Mac/Models/ModelInstaller.swift Mac/Models/ModelSetup.swift \
    Tools/ModelSetupCheck.swift -o "$work/check"
mkdir "$work/files"
/usr/bin/python3 -B Tools/model-test-server.py "$work/files" > "$work/port" &
server=$!
while [ ! -s "$work/port" ]; do sleep 0.1; done
"$work/check" "$(cat "$work/port")" "$work" "$PWD/Engine/models.json"
