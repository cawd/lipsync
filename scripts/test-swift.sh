#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
developer=${DEVELOPER_DIR:-$(xcode-select -p)}
plugin="$developer/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [[ $developer == */CommandLineTools && -f $plugin ]]; then
    # Some CLT distributions ship Swift Testing outside SwiftPM's default paths.
    swift test --disable-xctest -Xswiftc -load-plugin-library -Xswiftc "$plugin" \
        -Xlinker -rpath -Xlinker "$developer/Library/Developer/Frameworks" \
        -Xlinker -rpath -Xlinker "$developer/Library/Developer/usr/lib" "$@"
else
    swift test "$@"
fi
