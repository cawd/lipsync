#!/bin/bash
# Run from any directory. Use the pinned submodule or fetch the same revision for source archives.
set -euo pipefail
cd "$(dirname "$0")/../server"
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --audio ) ]]; then
    echo "Usage: scripts/setup-model.sh [--audio]" >&2
    exit 2
fi
rev=182b62837773ab01052d4ac21ef1d2203ea7d267
mkdir -p vendor models
if [[ ! -e vendor/auto_avsr/.git ]] && git ls-files --error-unmatch vendor/auto_avsr >/dev/null 2>&1; then
    git submodule update --init -- vendor/auto_avsr
fi
if [[ ! -e vendor/auto_avsr/.git ]]; then
    git clone https://github.com/mpc001/auto_avsr.git vendor/auto_avsr
    git -C vendor/auto_avsr checkout --detach "$rev"
fi
if [[ $(git -C vendor/auto_avsr rev-parse HEAD) != "$rev" ]]; then
    echo "Existing vendor/auto_avsr differs. Check out $rev or move your copy aside." >&2
    exit 1
fi
if [[ ! -x .venv/bin/python ]]; then uv venv --python 3.12; fi
uv pip install --python .venv/bin/python -r requirements-model.txt pytest
tmp=$(mktemp models/.download.XXXXXXXX)
trap 'rm -f "$tmp"' EXIT
fetch_checkpoint() {
    local file="models/$1" id=$2 expected=$3
    if [[ -f "$file" ]]; then
        if ! verify_checkpoint "$file" "$expected"; then
            echo "Unexpected checksum for $file. Leaving it untouched." >&2
            return 1
        fi
    else
        echo "Downloading $file from the Auto-AVSR model zoo…"
        curl -fLsS --retry 2 --max-time 900 -o "$tmp" \
            "https://drive.usercontent.google.com/download?id=$id&export=download&confirm=t" || return 1
        if ! verify_checkpoint "$tmp" "$expected"; then
            echo "Could not verify $file. Google Drive may be over quota." >&2
            return 1
        fi
        mv "$tmp" "$file" || return 1
    fi
    echo "Ready: $file"
}
verify_checkpoint() {
    if [[ ${#2} == 64 ]]; then
        [[ $(shasum -a 256 "$1" | cut -d' ' -f1) == "$2" ]]
    else
        # Upstream publishes only a short MD5 prefix for audio. Detect HTML/quota responses.
        [[ $(stat -f%z "$1") -gt 900000000 && $(md5 -q "$1") == "$2"* ]]
    fi
}
fetch_checkpoint vsr_trlrs2lrs3vox2avsp_base.pth 1r1kx7l9sWnDOCnaFHIGvOtzuhFyFA88_ \
    fbf7cd70ff1c0e694b3030fb779dbb4570f04e4b841d62f9296c229e94878ddb
if [[ ${1:-} == --audio ]]; then
    fetch_checkpoint asr_trlrs3vox2_base.pth 1YN9lwZN6iWn2qNQRpfpGpnf2r6ZTQqVT f0c5c ||
        fetch_checkpoint asr_trlrs3_base.pth 1IBMkI7XyZo8mF3rz109rXrMH7MyxRuiY 8af72 ||
        { echo "Audio unavailable. Visual-only decoding is ready." >&2; exit 1; }
fi
