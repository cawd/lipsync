#!/bin/bash
# Run from any directory. Relative input/output paths use the caller's directory.
set -euo pipefail
if [[ ${1:-} == --help || $# -ne 2 ]]; then
    echo "Usage: $0 INPUT_VIDEO_DIRECTORY NEW_OUTPUT_DIRECTORY" >&2
    echo "Writes one .gray per accepted clip plus metrics.jsonl for every input." >&2
    echo "Exit 1 means at least one clip failed. Exit 2 indicates a setup error." >&2
    if [[ ${1:-} == --help ]]; then exit 0; fi
    exit 2
fi
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -O -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
    "$root/scripts/crop-evaluation.swift" "$root/LipSyncApp/Capture/MouthCropper.swift" \
    "$root/LipSyncApp/Timeline/FrameTimeline.swift" -o "$scratch/crop"
"$scratch/crop" "$1" "$2"
