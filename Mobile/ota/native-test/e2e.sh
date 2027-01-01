#!/bin/bash
# Builds a Release simulator app pointed at a local update server and runs the
# end-to-end OTA checks. Replaces Mobile/ios. Set LIPSYNC_OTA_APP to reuse a build.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
mobile="$(cd "$here/../.." && pwd)"
work="$(cd "$mobile/.." && pwd)/.build/ota-e2e"
export PATH="$HOME/.local/share/lipsync-pods/bin:$PATH"
export LIPSYNC_OTA_TEST=1 LIPSYNC_CHANNEL=lab LIPSYNC_OTA_TEST_PORT="${LIPSYNC_OTA_TEST_PORT:-8797}"
export LIPSYNC_OTA_TEST_DIR="$work/server" CI=1 EXPO_NO_TELEMETRY=1 LANG=en_US.UTF-8
mkdir -p "$work"
node -e "require('$mobile/ota/lib/server.cjs').ensureTestKeys()"

app="${LIPSYNC_OTA_APP:-}"
if [ -z "$app" ]; then
    cd "$mobile"
    npx expo prebuild -p ios --clean --no-install
    (cd ios && pod install)
    workspace=$(echo ios/*.xcworkspace)
    scheme=$(basename "$workspace" .xcworkspace)
    echo "Building $scheme. Log: $work/build.log"
    if ! xcodebuild -workspace "$workspace" -scheme "$scheme" -configuration Release -sdk iphonesimulator \
        -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/dd" \
        ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO \
        ENTRY_FILE="$here/probe.tsx" build > "$work/build.log" 2>&1; then
        grep -E 'error:' "$work/build.log" | sort -u | head -20 >&2 || tail -20 "$work/build.log" >&2
        exit 1
    fi
    app=$(echo "$work"/dd/Build/Products/Release-iphonesimulator/*.app)
fi

udid="${LIPSYNC_OTA_SIMULATOR:-}"
if [ -z "$udid" ]; then
    read -r runtime type < <(xcrun simctl list runtimes -j | node -e '
      const all = JSON.parse(require("fs").readFileSync(0, "utf8")).runtimes.filter((r) => r.platform === "iOS" && r.isAvailable);
      const r = all[all.length - 1];
      console.log(r.identifier, r.supportedDeviceTypes.find((d) => d.productFamily === "iPhone").identifier);')
    udid=$(xcrun simctl create "LipSync OTA test" "$type" "$runtime")
    trap 'xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true; xcrun simctl delete "$udid" >/dev/null 2>&1 || true' EXIT
fi
xcrun simctl bootstatus "$udid" -b >/dev/null
node "$here/e2e.cjs" "$udid" "$app"
