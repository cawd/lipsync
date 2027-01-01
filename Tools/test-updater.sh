#!/bin/sh
# Usage: sh Tools/test-updater.sh [path/to/Sparkle.framework]
# Runs a real Sparkle update of a disposable app from a local feed, signed
# with a throwaway key. Without a path, Xcode resolves Sparkle first.
set -eu
cd "$(dirname "$0")/.."
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/lipsync-update-test.XXXXXXXX")" && pwd -P)
id="dev.lipsync.updatertest.t$$"
server=
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2>/dev/null; wait "$server" 2>/dev/null || true; fi
    defaults delete "$id" >/dev/null 2>&1 || true
    rm -rf "$HOME/Library/Caches/$id" "$HOME/Library/HTTPStorages/$id" \
        "$HOME/Library/Preferences/$id.plist" "$work"
}
trap cleanup EXIT

sparkle=${1:-}
if [ -z "$sparkle" ]; then
    xcodebuild -resolvePackageDependencies -project LipSync.xcodeproj -scheme "LipSync Mac" \
        -derivedDataPath .build/Updater >/dev/null
    sparkle=$(find .build/Updater/SourcePackages/artifacts -name Sparkle.framework -type d | head -1)
fi
mkdir -p "$work/lib" "$work/www" "$work/installed" "$work/new" "$work/newer"
ditto "$sparkle" "$work/lib/Sparkle.framework"

xcrun swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
    -module-cache-path "$work/cache" -F "$work/lib" -framework Sparkle \
    -Xlinker -rpath -Xlinker "$work/lib" -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    Mac/Updates/*.swift Mac/SparkleUpdater.swift Tools/UpdaterLiveCheck.swift -o "$work/check"

public=$("$work/check" sign "$work/key")
"$work/check" sign "$work/other" >/dev/null

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
base="http://127.0.0.1:$port"

make_app() { # folder build version
    app="$work/$1/UpdateCheck.app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
    cp "$work/check" "$app/Contents/MacOS/UpdateCheck"
    ditto "$work/lib/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
    plist="$app/Contents/Info.plist"
    cp Config/Mac-Info.plist "$plist"
    plutil -replace CFBundleIdentifier -string "$id" "$plist"
    plutil -replace CFBundleExecutable -string UpdateCheck "$plist"
    plutil -replace CFBundleName -string UpdateCheck "$plist"
    plutil -replace CFBundlePackageType -string APPL "$plist"
    plutil -replace CFBundleVersion -string "$2" "$plist"
    plutil -replace CFBundleShortVersionString -string "$3" "$plist"
    plutil -replace LSMinimumSystemVersion -string 15.0 "$plist"
    plutil -replace LSUIElement -bool YES "$plist"
    plutil -replace LipSyncChannel -string lab "$plist"
    plutil -replace SUFeedURL -string "$base/appcast.xml" "$plist"
    plutil -replace SUPublicEDKey -string "$public" "$plist"
    plutil -replace CheckFolder -string "$work" "$plist"
    codesign --force --deep --sign - "$app" 2>/dev/null
}
make_app installed 1 1.0.0
make_app new 2 2.0.0
make_app newer 3 3.0.0
pack() { # folder build
    /usr/bin/aa archive -a lzma -b 8m -exclude-field uid,gid,xat,acl \
        -D "$work/$1/UpdateCheck.app" -o "$work/www/$2.aar"
}
pack new 2
pack newer 3

feed() { # name key build
    archive="$work/www/$3.aar"
    signature=$("$work/check" sign "$work/$2" "$archive")
    cat > "$work/$1.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>Test</title><item><title>$3.0.0</title>
<sparkle:version>$3</sparkle:version><sparkle:shortVersionString>$3.0.0</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
<description sparkle:format="plain-text">Test notes</description>
<enclosure url="$base/$3.aar" length="$(stat -f %z "$archive")" type="application/octet-stream" sparkle:edSignature="$signature"/>
</item></channel></rss>
XML
}
feed good key 2
feed forged other 2
feed newer key 3
echo "<rss><channel><item>" > "$work/broken.xml"
cp "$work/forged.xml" "$work/www/appcast.xml"

python3 -m http.server "$port" --bind 127.0.0.1 -d "$work/www" >/dev/null 2>&1 &
server=$!
until curl -sf "$base/appcast.xml" >/dev/null; do sleep 0.1; done

touch "$work/log"
open -n "$work/installed/UpdateCheck.app"
waited=0
until grep -q -e "done" -e "FAIL" "$work/log" || [ "$waited" -ge 240 ]; do
    sleep 0.5
    waited=$((waited + 1))
done
cat "$work/log"
grep -q "3: done" "$work/log"
[ "$(plutil -extract CFBundleVersion raw "$work/installed/UpdateCheck.app/Contents/Info.plist")" = 3 ]
echo "Updater live check passed."
