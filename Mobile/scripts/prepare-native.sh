#!/bin/sh
# CocoaPods only compiles files inside the pod, so copy the shared Swift core in.
set -eu
cd "$(dirname "$0")/../.."
out=Mobile/modules/lipsync/ios/Generated
mkdir -p "$out"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp Shared/*.swift Phone/Camera.swift Phone/FaceCapture.swift Phone/PhoneStream.swift \
  Phone/ReadingTouch.swift Phone/SignalSwarm.swift Phone/Core/*.swift "$stage/"
# The phase type lives beside the SwiftUI light in the legacy app.
cat > "$stage/ReadingLightPhase.swift" <<'S'
import CoreGraphics
enum ReadingLight {
    enum Phase: Equatable {
        case idle
        case holding(at: CGPoint, progress: CGFloat)
        case locked
    }
}
S
rsync -rc --delete "$stage/" "$out/"
