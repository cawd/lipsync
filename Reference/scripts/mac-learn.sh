#!/bin/bash
# Invoked after an explicit correction. No downloads, account credentials or server.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../server"
if [[ ! -x .venv/bin/python ]]; then
    echo '{"state":"failed","message":"The local training environment is missing.","result":null}'
    exit 1
fi
export OMP_NUM_THREADS=2 MKL_NUM_THREADS=2 VECLIB_MAXIMUM_THREADS=2
exec /usr/bin/nice -n 10 .venv/bin/python mac_learn.py "$@"
