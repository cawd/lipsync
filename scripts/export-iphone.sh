#!/bin/bash
# Build both private visual backends from one checkpoint and speaker adapter.
set -euo pipefail
cd "$(dirname "$0")/../server"
if [[ ! -x .venv/bin/python || ! -d vendor/auto_avsr ]]; then
    echo 'Run ./scripts/setup-model.sh from the repository root first.' >&2
    exit 1
fi
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --verify ) ]]; then
    echo 'Usage: scripts/export-iphone.sh [--verify]' >&2
    exit 2
fi
umask 077
uv pip install --python .venv/bin/python 'coremltools==9.0' 'mlx==0.33.0'
.venv/bin/python export_coreml.py "$@"
.venv/bin/python export_ranker.py "$@"
.venv/bin/python export_mlx.py
.venv/bin/python export_vocabulary.py
echo 'Export complete. Run xcodegen generate from the repository root and rebuild LipSyncApp.'
