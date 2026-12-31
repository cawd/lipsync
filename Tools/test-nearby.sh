#!/bin/sh
# Run separately from test-phone-loopback.sh. Both use the phone’s loopback port.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/lipsync-nearby.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" -D LIPSYNC_LOOPBACK_TEST \
  Shared/*.swift Mac/Viewer.swift Mac/ReadingSession.swift Mac/WindowJoiner.swift Mac/SelfImprovement.swift Mac/USBReceiver.swift Mac/NearbyReceiver.swift \
  Phone/PhoneStream.swift Tools/TestPairingStore.swift Tools/NearbyCheck.swift -o "$work/test"
"$work/test"
