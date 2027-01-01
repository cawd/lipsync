#!/bin/bash
# Swift tests that run on a Mac without model weights or a phone.
set -euo pipefail
cd "$(dirname "$0")/../.."
swift test --scratch-path .build/swiftpm
sh Tools/test-self-improvement.sh
sh Tools/test-model-setup.sh
sh Tools/test-pairing.sh
if [ -f Tools/test-channel.sh ]; then sh Tools/test-channel.sh; fi
sh Mobile/ota/native-test/run.sh
