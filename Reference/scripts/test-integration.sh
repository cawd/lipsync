#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python=server/.venv/bin/python
if [[ ! -x "$python" ]]; then
    echo "Install the server dependencies first (see README.md)." >&2
    exit 1
fi
scratch=$(mktemp -d)
trap 'if [[ -n "${pid:-}" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; rm -rf "$scratch"' EXIT
unset LIPSYNC_MODEL LIPSYNC_AUDIO_MODEL LIPSYNC_LLM_URL LIPSYNC_SAMPLE_GIF
case "${1:-}" in
    --model)
        export LIPSYNC_MODEL="$PWD/server/models/vsr_trlrs2lrs3vox2avsp_base.pth"
        export LIPSYNC_SAMPLE_GIF="$PWD/server/vendor/auto_avsr/doc/cropped.gif"
        ;;
    "") ;;
    *) echo "Usage: scripts/test-integration.sh [--model]" >&2; exit 2 ;;
esac
export LIPSYNC_DATA="$scratch/data" LIPSYNC_TOKEN=integration
# Let the OS assign a private loopback port, even when a real server is running.
"$python" - "$scratch/port" <<'PY' &
import socket, sys, uvicorn
from pathlib import Path
sys.path.insert(0, 'server')
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    Path(sys.argv[1]).write_text(str(sock.getsockname()[1]))
    uvicorn.Server(uvicorn.Config('app:app', log_level='warning')).run(sockets=[sock])
PY
pid=$!
for ((attempt=0; attempt<400; attempt++)); do
    kill -0 "$pid"
    if [[ -s "$scratch/port" ]]; then
        export LIPSYNC_TEST_URL="http://127.0.0.1:$(cat "$scratch/port")"
        if curl --fail --silent -H "Authorization: Bearer $LIPSYNC_TOKEN" "$LIPSYNC_TEST_URL/health" >/dev/null; then
            scripts/test-swift.sh
            if [[ -n ${LIPSYNC_SAMPLE_GIF:-} ]]; then exit 0; fi
            "$python" -c 'from pathlib import Path; import os; assert (Path(os.environ["LIPSYNC_DATA"])/"parker/00.clip").read_bytes() == "Let’s meet up soon.\n".encode()+b"\x81"*25*88*88'
            exit 0
        fi
    fi
    sleep 0.1
done
echo "Server did not start." >&2
exit 1
