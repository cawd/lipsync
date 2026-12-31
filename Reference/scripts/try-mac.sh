#!/bin/bash
# Package a prebuilt Release, verify it offline, or explicitly opt into a single session.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")"
installed="$HOME/Applications/LipSync.app"
pin="$HOME/Library/Application Support/LipSync/Signing/identity.sha1"
[[ -s "$pin" ]] || { echo "Missing pinned identity." >&2; exit 1; }
identity=$(cat "$pin")
[[ "$identity" =~ ^[A-F0-9]{40}$ ]] || exit 1
identifier=$(plutil -extract CFBundleIdentifier raw "$installed/Contents/Info.plist")
[[ "$identifier" =~ ^[a-zA-Z0-9.-]+$ ]] || exit 1
rule="identifier \"$identifier\" and certificate leaf = H\"$identity\""
verify() { codesign --verify --strict -R="$rule" "$1"; }
verify "$installed"
compare() {
    verify "$1"
    # The installed app and preview must be interchangeable to code signing.
    diff -q <(codesign -dr - "$installed" 2>&1 | grep '^designated =>') \
            <(codesign -dr - "$1" 2>&1 | grep '^designated =>')
    diff -q <(codesign -d --entitlements - "$installed" 2>/dev/null) \
            <(codesign -d --entitlements - "$1" 2>/dev/null)
    for field in NSCameraUsageDescription NSMicrophoneUsageDescription NSAppleEventsUsageDescription; do
        [[ "$(plutil -extract "$field" raw "$installed/Contents/Info.plist" 2>/dev/null || true)" == \
           "$(plutil -extract "$field" raw "$1/Contents/Info.plist" 2>/dev/null || true)" ]] || {
            echo "Privacy description changed for $field" >&2; exit 1;
        }
    done
}
case "${1:-}" in
    --package)
        bundle=../DerivedData/Build/Products/Release/LipSync.app
        compare "$bundle"
        folder=$(mktemp -d "$HOME/Applications/LipSync Preview.XXXXXXXX")
        ditto -c -k --keepParent --zlibCompressionLevel 0 "$bundle" "$folder/Preview.zip"
        install -m 700 ./try-mac.sh "$folder/Try LipSync.command"
        (cd "$folder"; shasum -a 256 Preview.zip > SHA256)
        "$folder/Try LipSync.command" --verify-only
        echo "$folder/Try LipSync.command"
        exit 0 ;;
    --verify-only) ;;
    '')
        if pgrep -x LipSync >/dev/null; then
            echo "Quit LipSync from its menu bar first. The installed app has been left running." >&2
            exit 2
        fi ;;
    *) exit 64 ;;
esac
[[ -f Preview.zip && -f SHA256 ]] || { echo "Run the packaged launcher." >&2; exit 1; }
[[ "$(shasum -a 256 Preview.zip)" == "$(cat SHA256)" ]] || { echo "Preview checksum failed." >&2; exit 1; }
scratch=$(mktemp -d "${TMPDIR:-/tmp}/LipSync.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
ditto -x -k Preview.zip "$scratch"
preview="$scratch/LipSync.app"
compare "$preview"
if [[ "${1:-}" == --verify-only ]]; then echo "Verified signed preview and installed identity."; exit 0; fi
echo "Preview only. Model changes reset on quit. Corrections and other settings are shared."
echo "Keep this window open until you quit the preview, then reopen LipSync from Applications."
open -W -n "$preview" --args --preview
