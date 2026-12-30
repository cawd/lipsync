#!/bin/bash
# Local Apple silicon build. The signed app can transcribe without the checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -d server/models/LipRanker.mlpackage || ! -s server/models/tokens.json ||
      ( ! -s server/models/MacReader.safetensors && ! -s server/models/LipReader.safetensors ) ]]; then
    echo 'Restore the Mac models with python3 scripts/restore_models.py mac or run ./scripts/setup-model.sh and ./scripts/export-iphone.sh first.' >&2
    exit 1
fi
if [[ -s server/models/LipReader.safetensors && ( ! -s server/models/MacReader.safetensors ||
      server/models/LipReader.safetensors -nt server/models/MacReader.safetensors ||
      server/benchmark_quantization.py -nt server/models/MacReader.safetensors ) ]]; then
    (cd server && .venv/bin/python benchmark_quantization.py --export models/MacReader.safetensors --bits 6)
fi
if [[ ! -s server/models/unigram-scores.json || server/models/tokens.json -nt server/models/unigram-scores.json ]]; then
    server/.venv/bin/python server/export_vocabulary.py
fi
app="$PWD/DerivedData/Build/Products/Release/LipSync.app"
dest="$HOME/Applications/LipSync.app"
for path in "$app" "$dest"; do
    if pgrep -f -x "$path/Contents/MacOS/LipSync( .*)?" >/dev/null; then
        echo 'Quit LipSync from the menu bar before updating it.' >&2
        exit 1
    fi
done
identity=$(./scripts/mac-identity.sh)
xcodegen generate
xcodebuild -quiet -project LipSync.xcodeproj -scheme LipSyncMac -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/DerivedData" -jobs 6 \
    LIPSYNC_MAC_SIGNING_IDENTITY="$identity" build
identifier=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
requirement="identifier \"$identifier\" and certificate leaf = H\"$identity\""
codesign --verify --strict -R="$requirement" "$app"
if [[ "${1:-}" == "--test" ]]; then
    exec "$app/Contents/MacOS/LipSync" --smoke-test
fi
mkdir -p "$HOME/Applications"
if [[ -e "$dest" || -L "$dest" ]]; then
    if [[ -L "$dest" || "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist")" != "$identifier" ]]; then
        echo "Another app is installed at $dest. Choose a different location." >&2
        exit 1
    fi
fi
staging=$(mktemp -d "$HOME/Applications/.lipsync.XXXXXXXX")
trap 'if [[ -d "$staging/previous.app" && ! -e "$dest" ]]; then mv "$staging/previous.app" "$dest"; fi; rm -rf "$staging"' EXIT
# Keep one launchable copy. Otherwise Quit & Reopen after a privacy change
# can start the Xcode build in DerivedData instead of the installed app.
mv "$app" "$staging/LipSync.app"
codesign --verify --strict -R="$requirement" "$staging/LipSync.app"
if [[ -d "$dest" ]]; then mv "$dest" "$staging/previous.app"; fi
mv "$staging/LipSync.app" "$dest"
if [[ -x server/.venv/bin/python ]]; then server/.venv/bin/python server/seed_phrases.py; fi
open "$dest"
