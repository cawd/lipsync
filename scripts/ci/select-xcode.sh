#!/bin/bash
# Use the requested Xcode, or the newest installed one.
set -euo pipefail
wanted="/Applications/Xcode_${LIPSYNC_XCODE_VERSION:-27.3}.app"
if [ ! -d "$wanted" ]; then
    wanted=$(find /Applications -maxdepth 1 -name 'Xcode_[0-9]*.app' | sort -V | tail -1)
    [ -n "$wanted" ] || { echo "::error::No Xcode found on this runner"; exit 1; }
    echo "::warning::Requested Xcode is missing; using $wanted"
fi
sudo xcode-select -s "$wanted/Contents/Developer"
xcodebuild -version
