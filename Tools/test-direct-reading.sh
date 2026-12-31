#!/bin/sh
# Requires the installed reader models, Metal and a free TCP loopback port 53741.
# Run separately from test-phone-loopback.sh and test-nearby.sh.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/lipsync-direct.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
  -D APPCLIP -D LIPSYNC_CLIP_PREVIEW -D LIPSYNC_LOOPBACK_TEST \
  Shared/*.swift Mac/Viewer.swift Mac/ReadingSession.swift Mac/WindowJoiner.swift Mac/SelfImprovement.swift Mac/ReaderProcess.swift \
  Mac/USBReceiver.swift Mac/NearbyReceiver.swift Mac/ClipCode.swift Mac/ClipPreview.swift \
  Phone/PhoneStream.swift Tools/TestPairingStore.swift Tools/test-direct-reading.swift -o "$work/test"
# Test mode confines the actual transport to loopback. The private address
# selects the Clip's wireless framing instead of USB. No camera or real keys.
LIPSYNC_SETUP_KEY="$(/usr/bin/openssl rand -hex 32)" LIPSYNC_ENGINE="$PWD/Engine" LIPSYNC_PREVIEW_MAC=192.168.0.15 LIPSYNC_PREVIEW_PORT=53741 "$work/test"
