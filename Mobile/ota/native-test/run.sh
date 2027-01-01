#!/bin/sh
# Unit tests for the launch guard. Needs only a Swift compiler.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d "${TMPDIR:-/tmp}/lipsync-guard.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library ../../modules/lipsync/ios/Updates/LaunchGuard.swift GuardCheck.swift -o "$work/test"
"$work/test"
