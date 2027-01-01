#!/bin/bash
# Import the Developer ID certificate into a throwaway keychain on CI.
#   scripts/ci/keychain.sh setup | cleanup
set -euo pipefail
keychain="${RUNNER_TEMP:?}/lipsync-signing.keychain-db"

case "${1:-}" in
setup)
    : "${MACOS_CERTIFICATE_P12:?}" "${MACOS_CERTIFICATE_PASSWORD:?}"
    p12="$RUNNER_TEMP/certificate.p12"
    trap 'rm -f "$p12"' EXIT
    (umask 077 && printf '%s' "$MACOS_CERTIFICATE_P12" | base64 --decode > "$p12")
    password=$(openssl rand -hex 24)
    echo "::add-mask::$password"
    security create-keychain -p "$password" "$keychain"
    security set-keychain-settings -lut 7200 "$keychain"
    security unlock-keychain -p "$password" "$keychain"
    curl -fsSL --retry 3 -o "$RUNNER_TEMP/DeveloperIDG2CA.cer" \
        https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer
    security import "$RUNNER_TEMP/DeveloperIDG2CA.cer" -k "$keychain" >/dev/null
    security import "$p12" -k "$keychain" -P "$MACOS_CERTIFICATE_PASSWORD" \
        -T /usr/bin/codesign -T /usr/bin/security >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
    existing=()
    while IFS= read -r line; do existing+=("$line"); done < <(security list-keychains -d user | tr -d ' "')
    security list-keychains -d user -s "$keychain" "${existing[@]}"
    echo "LIPSYNC_KEYCHAIN=$keychain" >> "${GITHUB_ENV:?}"
    ;;
cleanup)
    if [ -e "$keychain" ]; then security delete-keychain "$keychain"; fi
    ;;
*)
    echo "usage: $0 setup|cleanup" >&2
    exit 2
    ;;
esac
