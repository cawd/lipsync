#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# Same-file extension exercises private key transitions without installing a tap.
{ cat LipSyncMac/Shortcut.swift; echo; cat Tests/Mac/Shortcuts.swift; } > "$scratch/Probe.swift"
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
    "$scratch/Probe.swift" LipSyncMac/TextDestination.swift Tests/Mac/Paste.swift LipSyncMac/Learning.swift LipSyncApp/Decoding/LipDecoder.swift -o "$scratch/check"
"$scratch/check"
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
    Tests/Mac/VisualMemoryChecks.swift LipSyncMac/{Learning,VisualMemory}.swift \
    LipSyncApp/Decoding/{LipDecoder,VisualPhraseMatcher,PersonalNames}.swift -o "$scratch/visual"
"$scratch/visual"
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
    Tests/Mac/LearningArchiveChecks.swift LipSyncMac/{Learning,LearningArchive}.swift \
    LipSyncApp/Decoding/{LipDecoder,PersonalNames}.swift -o "$scratch/archive"
"$scratch/archive"
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
    Tests/Mac/CaptureChecks.swift LipSyncMac/{MacCamera,PracticeStore}.swift LipSyncApp/Capture/MouthCropper.swift \
    LipSyncApp/Timeline/{FrameTimeline,MouthActivity}.swift LipSyncApp/Decoding/LipDecoder.swift -o "$scratch/capture"
"$scratch/capture"
xcrun swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos15.0 \
    Tests/Mac/PreviewChecks.swift LipSyncMac/ResearchReader.swift LipSyncApp/Decoding/LipDecoder.swift -o "$scratch/LipSyncPreviewCheck"
"$scratch/LipSyncPreviewCheck" --preview
"$scratch/LipSyncPreviewCheck"
