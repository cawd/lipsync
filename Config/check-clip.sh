#!/bin/sh
# Sanity check the optional "LipSync Phone + Clip" archive before export.
# App Store Connect's uncompressed, thinned variants remain authoritative.
set -eu
archive=${1:?Pass the path to the LipSync Phone + Clip xcarchive}
host="$archive/Products/Applications/LipSync Capture with Clip.app"
clip="$host/AppClips/LipSync Clip.app"

check_clip() {
    if ! "$@"; then
        echo "App Clip check failed: $*" >&2
        exit 1
    fi
}

check_clip test -d "$clip"
parent_id=$(plutil -extract CFBundleIdentifier raw "$host/Info.plist")
check_clip test "$(plutil -extract CFBundleIdentifier raw "$clip/Info.plist")" = "$parent_id.Clip"
check_clip test -n "$(plutil -extract NSCameraUsageDescription raw "$clip/Info.plist")"
check_clip test "$(plutil -type NSAppClip "$clip/Info.plist")" = dictionary
for key in NSBonjourServices NSLocalNetworkUsageDescription; do
    if plutil -type "$key" "$clip/Info.plist" >/dev/null 2>&1; then
        echo "Unexpected wireless permission in the USB-only Clip: $key" >&2
        exit 1
    fi
done
bytes=$(find "$clip" -type f -exec stat -f '%z' {} + | awk '{sum += $1} END {print sum + 0}')
check_clip test "$bytes" -gt 0
check_clip test "$bytes" -le 15000000
echo "Embedded LipSync Clip checked ($bytes bytes before thinning)."
