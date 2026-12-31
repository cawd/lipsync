#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p server/models
out=$(mktemp -d server/models/.cleaner.XXXXXX)
trap 'rm -rf "$out"' EXIT
xcrun swiftc -O -parse-as-library LipSyncApp/Decoding/{LipDecoder,LocalCleanup}.swift \
    server/LocalCleanupCLI.swift -o "$out/LipSyncClean"
mv "$out/LipSyncClean" server/models/LipSyncClean
