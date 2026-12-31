#!/bin/bash
# Run from the checkout after installing the server model environment:
#   bash scripts/cleanup-study.sh --corpus /tmp/ls-wild
#   bash scripts/cleanup-study.sh --masked
# Optional: set CLEANUP_STUDY_DIR to a dedicated cache to reuse the pinned
# public 269 MB or 45 MB checkpoint and isolated Python dependencies across runs.
# Default is a throwaway directory. No server or app processes are started.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
python="$root/server/.venv/bin/python"
if [[ ! -x "$python" ]]; then
    echo "Set up server/.venv with PyTorch first." >&2
    exit 1
fi
if [[ -z ${CLEANUP_STUDY_DIR:-} ]]; then
    CLEANUP_STUDY_DIR=$(mktemp -d)
    trap 'rm -rf "$CLEANUP_STUDY_DIR"' EXIT
fi
mkdir -p "$CLEANUP_STUDY_DIR"
cache=$(cd "$CLEANUP_STUDY_DIR" && pwd)
base=https://huggingface.co/HuggingFaceTB/SmolLM2-135M/resolve/93efa2f097d58c2a74874c7e644dbc9b0cee75a2
fetch() {
    local file="$cache/$1"
    if [[ ! -f "$file" ]]; then
        curl -fsSL --max-filesize 270000000 "$base/${3:-$1}" -o "$file.pending"
        printf '%s  %s\n' "$2" "$file.pending" | shasum -a 256 -c -
        mv "$file.pending" "$file"
    else
        printf '%s  %s\n' "$2" "$file" | shasum -a 256 -c -
    fi
}
if [[ " $* " == *" --masked "* ]]; then
    base=https://huggingface.co/google/bert_uncased_L-4_H-256_A-4/resolve/43ca9bbcdffc2f4220d09f6e4fc48c28bfffeede
    fetch masked.safetensors a87bf8a95a0de735b9be59e3e00ad3ca365fcd331e0bc0265c8df44e4dbfb98a model.safetensors
    base=https://huggingface.co/google/bert_uncased_L-4_H-512_A-8/resolve/606e4d55252882ac25ba1f1d1a182075830f5a90
    fetch vocab.txt 07eced375cec144d27c900241f3e339478dec958f92fddbc551f295c992038a3
else
    fetch config.json 1d556eab73b69c7f11f64c557a2f9c6f440bd4c6b89bb2584a6b498c92603843
    fetch tokenizer.json 9ca9acddb6525a194ec8ac7a87f24fbba7232a9a15ffa1af0c1224fcd888e47c
    fetch model.safetensors 80521b40281d6ce74e35c9282c22539e75aa0ac8578892b2a59955ef78d55da1
fi
uv pip install --python "$python" --target "$cache/lib" --upgrade --no-deps --only-binary :all: \
    tokenizers==0.23.3 safetensors==0.8.0
export PYTHONPATH="$cache/lib" OMP_NUM_THREADS=2 VECLIB_MAXIMUM_THREADS=2 TOKENIZERS_PARALLELISM=false
if [[ " $* " == *" --prepare-only "* ]]; then
    echo "Verified checkpoint and dependencies in $cache"
    exit 0
fi
"$python" -B "$root/scripts/cleanup-study.py" --model "$cache" "$@"
