#!/bin/sh
# From the repository root on macOS 15+ with Xcode: sh Tools/test-phone-loopback.sh
# Check both ends of the controls. Only the phone test opens a loopback socket.
# No camera, USB device or models needed.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/lipsync-phone-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
check_phone_stream() {
    xcrun swiftc -swift-version 6 "$@" -target "$(uname -m)-apple-macosx15.0" \
        -module-cache-path "$work/cache" \
        Shared/FaceFrame.swift Shared/FaceWire.swift Shared/TongueMesh.swift Shared/LipMotion.swift Shared/ReadingWire.swift Shared/PairingStore.swift Shared/NearbyPairing.swift \
        Phone/PhoneStream.swift Tools/TestPairingStore.swift Tools/PhoneLoopback.swift -o "$work/test"
    "$work/test"
}
check_phone_stream
check_phone_stream -D APPCLIP
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$work/cache" \
    Shared/FaceFrame.swift Shared/ReadingWire.swift Shared/PairingStore.swift Shared/NearbyPairing.swift Mac/ReadingSession.swift Mac/WindowJoiner.swift Mac/SelfImprovement.swift \
    Tools/TestPairingStore.swift Tools/ReadingSessionCheck.swift -o "$work/session"
"$work/session"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$work/cache" \
    Shared/ReadingWire.swift Mac/WindowJoiner.swift Tools/WindowJoinerCheck.swift -o "$work/joiner"
"$work/joiner"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$work/cache" \
    Phone/ReadingTouch.swift Tools/ReadingTouchCheck.swift -o "$work/touch"
"$work/touch"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$work/cache" \
    Mac/HoldShortcut.swift Tools/HoldShortcutCheck.swift -o "$work/shortcut"
"$work/shortcut"
