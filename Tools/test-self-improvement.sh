#!/bin/sh
# From the repository root: sh Tools/test-self-improvement.sh
# Checks review handling and the learning protocol with test doubles.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/lipsync-learn-test.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
build() {
    out=$1
    shift
    xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx15.0" \
        -module-cache-path "$work/cache" "$@" -o "$work/$out"
    "$work/$out"
}
build session Shared/FaceFrame.swift Shared/ReadingWire.swift Shared/PairingStore.swift Shared/NearbyPairing.swift \
    Mac/ReadingSession.swift Mac/WindowJoiner.swift Mac/SelfImprovement.swift Mac/TypedText.swift Tools/SelfImprovementCheck.swift
build reader Shared/ReadingWire.swift Mac/ReaderProcess.swift Mac/SelfImprovement.swift \
    Tools/ReaderLearningCheck.swift
build preferences Mac/LipPreferences.swift Mac/HoldShortcut.swift Tools/PreferencesCheck.swift
build prompt Mac/CorrectionPromptModel.swift Mac/IndicatorPlacement.swift Mac/IndicatorPresence.swift Mac/IndicatorDisplay.swift Tools/CorrectionPromptCheck.swift
build indicator Mac/IndicatorPlacement.swift Mac/IndicatorPresence.swift Mac/IndicatorDisplay.swift Tools/IndicatorPlacementCheck.swift
build typed Mac/TypedText.swift Tools/TypedTextCheck.swift
build cursor Mac/TypedText.swift Mac/SelfImprovement.swift Mac/CursorInsertion.swift Tools/CursorInsertionCheck.swift
build dock Mac/SettingsDock.swift Tools/SettingsDockCheck.swift
build menu Mac/Updates/*.swift Mac/StatusMenuContent.swift Tools/StatusMenuCheck.swift
build statusbox Mac/StatusBoxLayout.swift Tools/StatusBoxCheck.swift
build statusmessage Mac/StatusMessage.swift Tools/StatusMessageCheck.swift
build firstuse Mac/HoldShortcut.swift Mac/FirstUseModel.swift Tools/FirstUseCheck.swift
