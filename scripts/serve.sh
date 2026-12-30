#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../server"
if [[ ! -x .venv/bin/uvicorn ]]; then
    echo "Run scripts/setup-model.sh first." >&2
    exit 1
fi
host=${LIPSYNC_HOST:-}
if [[ -z "$host" ]] && command -v tailscale >/dev/null; then
    host=$(tailscale ip -4 2>/dev/null || true)
fi
if [[ -z "$host" ]]; then
    echo 'Connect Tailscale or set LIPSYNC_HOST to your Mac’s private IPv4 address.' >&2
    exit 1
fi
export LIPSYNC_MODEL=${LIPSYNC_MODEL:-"$PWD/models/vsr_trlrs2lrs3vox2avsp_base.pth"}
if [[ ! -f "$LIPSYNC_MODEL" ]]; then
    echo "Missing visual checkpoint. Run scripts/setup-model.sh first." >&2
    exit 1
fi
if [[ -z ${LIPSYNC_TOKEN:-} ]]; then
    umask 077
    mkdir -p data
    if [[ ! -s data/server-token ]]; then
        openssl rand -hex 24 > data/server-token
    fi
    LIPSYNC_TOKEN=$(cat data/server-token)
    [[ -n "$LIPSYNC_TOKEN" ]] || exit 1
    export LIPSYNC_TOKEN
    echo 'Copy your token from the repo root with  pbcopy < server/data/server-token'
fi
echo "In LipSync, use http://$host:8765 and tap Test connection once startup completes."
exec .venv/bin/uvicorn app:app --host "$host" --port 8765 --no-access-log
