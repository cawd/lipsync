#!/bin/bash
# Keep the signing key in the user's login keychain. Only the public certificate
# fingerprint is saved separately. Never silently switch to an ad hoc signature.
set -euo pipefail
umask 077
identity='LipSync Local Development'
keychain="$HOME/Library/Keychains/login.keychain-db"
folder="$HOME/Library/Application Support/LipSync/Signing"
pin="$folder/identity.sha1"
mkdir -p "$folder"

find_identity() {
    /usr/bin/security find-identity -p codesigning "$keychain" |
        awk -F '"' -v subject="$identity" '$2 == subject { split($1, parts, " "); if (!seen[parts[2]]++) print parts[2] }'
}
found=$(find_identity)
if [[ -s "$pin" ]]; then
    signing=$(cat "$pin")
    if [[ ! "$signing" =~ ^[0-9A-F]{40}$ ]] || ! grep -Fxq "$signing" <<< "$found"; then
        echo 'The pinned LipSync identity is missing from the login keychain. Refusing to replace it.' >&2
        exit 1
    fi
    echo "$signing"
    exit 0
fi
if [[ -z "$found" ]]; then
    scratch=$(mktemp -d "$folder/.key.XXXXXX")
    trap 'rm -rf "$scratch"' EXIT
    cat > "$scratch/cert.cnf" <<'CONF'
[req]
prompt=no
distinguished_name=subject
x509_extensions=signing
[subject]
CN=LipSync Local Development
O=LipSync
[signing]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
subjectKeyIdentifier=hash
CONF
    /usr/bin/openssl req -new -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
        -config "$scratch/cert.cnf" -keyout "$scratch/key" -out "$scratch/cert" 2>"$scratch/status" ||
        { cat "$scratch/status" >&2; exit 1; }
    wrapping=$(/usr/bin/openssl rand -hex 24)
    /usr/bin/openssl pkcs12 -export -in "$scratch/cert" -inkey "$scratch/key" \
        -name "$identity" -out "$scratch/signing.p12" -passout stdin <<< "$wrapping"
    /usr/bin/security import "$scratch/signing.p12" -k "$keychain" -f pkcs12 -P "$wrapping" \
        -x -T /usr/bin/codesign >&2
    found=$(find_identity)
fi
if [[ ! "$found" =~ ^[0-9A-F]{40}$ ]]; then
    echo 'Expected one LipSync Local Development identity in the login keychain.' >&2
    exit 1
fi
printf '%s\n' "$found" > "$pin"
echo "$found"
