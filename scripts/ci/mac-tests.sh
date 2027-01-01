#!/bin/bash
# Swift tests that run on a Mac without model weights or a phone.
set -euo pipefail
cd "$(dirname "$0")/../.."
swift test --scratch-path .build/swiftpm
sh Tools/test-self-improvement.sh
if [ -f Tools/test-model-setup.sh ]; then sh Tools/test-model-setup.sh; fi
