#!/bin/bash
# Use the requested Xcode, or the newest installed one unless LIPSYNC_XCODE_STRICT is true.
set -euo pipefail
version="${LIPSYNC_XCODE_VERSION:-27.3}"
wanted="/Applications/Xcode_${version}.app"
if [ ! -d "$wanted" ]; then
    if [ "${LIPSYNC_XCODE_STRICT:-}" = true ]; then
        echo "::error::Xcode $version is missing on this runner. Installed: $(cd /Applications && echo Xcode*.app)." \
            "Set the LIPSYNC_XCODE_VERSION or LIPSYNC_MAC_RUNNER repository variable."
        exit 1
    fi
    wanted=$(find /Applications -maxdepth 1 -name 'Xcode_[0-9]*.app' | sort -V | tail -1)
    [ -n "$wanted" ] || { echo "::error::No Xcode found on this runner"; exit 1; }
    echo "::warning::Requested Xcode is missing; using $wanted"
fi
sudo xcode-select -s "$wanted/Contents/Developer"
xcodebuild -version
