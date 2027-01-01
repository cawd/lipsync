#!/bin/sh
# Run alone. Uses the same private loopback port as the other phone checks.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/lipsync-camera-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
    -D APPCLIP -D LIPSYNC_LOOPBACK_TEST -module-cache-path "$work/cache" \
    Shared/FaceFrame.swift Shared/FaceWire.swift Shared/TongueMesh.swift \
    Shared/LipMotion.swift Shared/ReadingWire.swift Shared/PairingStore.swift Shared/NearbyPairing.swift \
    Mac/USBReceiver.swift Mac/NearbyReceiver.swift Phone/ReadingTouch.swift \
    Phone/CaptureApp.swift Phone/PhoneStream.swift Tools/TestPairingStore.swift \
    Tools/CameraSetupCheck.swift -o "$work/check"
# Each Clip launch owns a single temporary invitation.
for scenario in permissionFirst foregroundFirst cameraInterrupt cancel deny disconnect; do
    LIPSYNC_SETUP_KEY="$(/usr/bin/openssl rand -hex 32)" LIPSYNC_PREVIEW_MAC=192.168.1.2 \
        LIPSYNC_PREVIEW_PORT=53741 "$work/check" "$scenario"
done
