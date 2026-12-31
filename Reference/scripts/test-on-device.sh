#!/bin/bash
# Mac CPU smoke test with the exact local Core ML fallback and public sample.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
for name in LipReader LipRanker; do
    xcrun coremlcompiler compile "server/models/$name.mlpackage" "$scratch"
done
LIPSYNC_LOCAL_MODELS="$scratch" ./scripts/test-swift.sh
