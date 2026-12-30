@main struct Probe {
    @MainActor static func main() async throws {
        precondition(Shortcut.standard.valid && Shortcut.standard.label == "Right Option")
        precondition(!Shortcut(code: UInt32(kVK_ANSI_L), modifiers: 0, key: "L").valid)
        precondition(!Shortcut(code: UInt32(kVK_ANSI_L), modifiers: UInt32(shiftKey), key: "L").valid)
        precondition(Shortcut(code: UInt32(kVK_Space), modifiers: UInt32(optionKey | controlKey), key: "Space").label == "⌃⌥Space")
        let right = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICERALTKEYMASK))
        let left = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICELALTKEYMASK))
        precondition(OptionChange(code: kVK_RightOption, flags: right) == .press)
        precondition(OptionChange(code: kVK_RightOption, flags: .maskAlternate) == .press)
        precondition(OptionChange(code: kVK_RightOption, flags: []) == .release)
        precondition(OptionChange(code: kVK_Option, flags: left) == .cancel)
        precondition(OptionChange(code: kVK_RightOption, flags: left) == .cancel)
        precondition(OptionChange(code: kVK_RightOption, flags: left.union(right)) == .cancel)
        precondition(OptionChange(code: kVK_RightOption, flags: right.union(.maskShift)) == .cancel)
        precondition(OptionChange(code: kVK_Control, flags: right.union(.maskControl)) == .cancel)
        // A previously denied request can return without any UI.
        var opened: [String] = []
        var requested = false
        let success = ShortcutController.openMonitoringSettings(request: { requested = true }, open: {
            precondition(requested)
            opened.append($0.absoluteString)
            return true
        })
        precondition(success && opened == ["x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"])
        opened.removeAll()
        precondition(ShortcutController.openMonitoringSettings(request: {}, open: {
            opened.append($0.absoluteString)
            return opened.count == 2
        }))
        precondition(opened.last?.hasSuffix("?Privacy") == true)
        precondition(!ShortcutController.openMonitoringSettings(request: {}, open: { _ in false }))
        let ctrl = ShortcutController()
        ctrl.exercise()
        try checkLearningQueue()
        try await checkLiveLearning()
        checkInsertion()
        print("Shortcut validation, modifier sides, simultaneous keys, repeated events, release and cancellation passed.")
    }
}

/// A disposable process with the trainer's protocol, isolated from all app data.
@MainActor private func checkLiveLearning() async throws {
    let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = LearningStore(root: directory)
    let status = directory.appendingPathComponent("status.json")
    let trainer = directory.appendingPathComponent("mock-trainer")
    try Data(#"{"state":"failed","message":"Previous failure"}"#.utf8).write(to: status)
    let script = """
    #!/bin/sh
    cd "$(dirname "$0")" || exit 1
    sleep 0.45
    echo '{"state":"learning","message":"Training on your Mac · Pass 3 of 4"}' > status.json
    sleep 0.8
    echo '{"state":"ready","message":"OK","result":{"words":9,"stock":5,"candidate":1,"active":1,"selected":"new"}}'
    """
    try Data(script.utf8).write(to: trainer)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: trainer.path)
    var badges = [String]()
    let report = try await store.run(trainer: trainer.path) { badges.append($0.badge) }
    precondition(badges == ["Pass 3/4"] && report.indicator.badge == "Updated")
    print("Live worker progress and independent final report passed.")
}

private extension ShortcutController {
    func exercise() {
        var actions = ""
        onPress = {actions += "P"}
        onRelease = {actions += "R"}
        onCancel = {actions += "C"}
        apply(.press)
        apply(.press)
        apply(.release)
        apply(.release)
        apply(.press)
        apply(.cancel)
        apply(.release)
        apply(.press)
        stop()
        precondition(actions == "PRPCPC")
    }
}

private func checkLearningQueue() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = LearningStore(root: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let frame = Data(repeating: 100, count: MouthClip.frameSize)
    let clip = MouthClip(frames: Array(repeating: frame, count: 25))
    precondition(!store.needsRun)
    try store.save(clip: clip, original: "Are you their", phrase: "Are you there?")
    let jobs = try FileManager.default.contentsOfDirectory(at: store.pending, includingPropertiesForKeys: nil)
    precondition(store.needsRun && jobs.count == 1 && UUID(uuidString: jobs[0].lastPathComponent) != nil)
    let data = try Data(contentsOf: jobs[0].appendingPathComponent("frames.gray"))
    let metadata = try Data(contentsOf: jobs[0].appendingPathComponent("metadata.json"))
    let values = try JSONDecoder().decode([String: String].self, from: metadata)
    precondition(values["original"] == "Are you their" && values["phrase"] == "Are you there?")
    precondition(values["clip"] == "683a09eebebca38e6e5fa8a0a50988420adeb472e5a017e9e297619c1e5f669c")
    precondition(values["kind"] == "corrected" && values["mode"] == "silent")
    precondition(UUID(uuidString: values["sessionID"]!) != nil)
    precondition(ISO8601DateFormatter().date(from: values["createdAt"]!) != nil)
    precondition(data == Data(repeating: 100, count: 25 * MouthClip.frameSize))
    try FileManager.default.removeItem(at: jobs[0])
    let session = UUID()
    try store.save(clip: clip, original: "Correct", phrase: "Correct", confirmed: true, sessionID: session)
    let confirmedJobs = try FileManager.default.contentsOfDirectory(at: store.pending, includingPropertiesForKeys: nil)
    let confirmed = try JSONDecoder().decode([String: String].self,
        from: Data(contentsOf: confirmedJobs[0].appendingPathComponent("metadata.json")))
    precondition(confirmed["kind"] == "confirmed" && confirmed["sessionID"] == session.uuidString)
    try FileManager.default.removeItem(at: confirmedJobs[0])
    do {
        try store.save(clip: clip, original: "Incorrect", phrase: "Correct", confirmed: true)
        preconditionFailure("An edit cannot be a confirmation")
    } catch DecodeError.server { }
    try checkLearningStatus(store)
    print("Local correction queue passed.")
}

private func checkLearningStatus(_ store: LearningStore) throws {
    let report = store.root.appendingPathComponent("status.json")
    func persist(_ json: String) throws -> LearningIndicator {
        try Data(json.utf8).write(to: report, options: .atomic)
        return store.status!.indicator
    }
    let phases = [
        ("Preparing calibration clips and corrections", "Training"),
        ("Checking the stock model on six held-out phrases", "Checking"),
        ("Training on your Mac · Pass 2 of 4", "Pass 2/4"),
        ("Comparing results on the six held-out phrases", "Checking"),
        ("Installing the selected model", "Saving")
    ]
    for (phase, badge) in phases {
        let progress = try persist(#"{"state":"learning","message":"\#(phase)"}"#)
        precondition(progress.running && !progress.retry && progress.badge == badge && progress.detail == phase)
        precondition(store.needsRun)
    }
    let ready = #"{"state":"ready","message":"OK","result":{"words":27,"stock":9,"candidate":3,"active":3,"selected":"new"}}"#
    let updated = try persist(ready)
    precondition(updated.badge == "Updated" && !updated.running && !updated.retry)
    precondition(updated.detail.contains("3 word errors") && updated.detail.contains("27 held-out words"))
    precondition(!store.needsRun)
    for selected in ["previous", "stock"] {
        let kept = try persist(#"{"state":"ready","message":"OK","result":{"words":27,"stock":3,"candidate":7,"active":3,"selected":"\#(selected)"}}"#)
        precondition(kept.badge == "Kept best" && !kept.running && !kept.retry)
        precondition(kept.title.contains(selected) && kept.detail.contains("7"))
    }
    let flag = store.root.appendingPathComponent(".needs-training")
    try Data().write(to: flag)
    precondition(store.needsRun)
    let waiting = try persist(#"{"state":"waiting","message":"Finish calibration."}"#)
    precondition(waiting.retry && !waiting.running && !store.needsRun)
    let failed = #"{"state":"failed","message":"The local training environment is missing."}"#
    let paused = try persist(failed)
    precondition(paused.badge == "Paused" && paused.retry && !paused.running && !store.needsRun)
    for (json, code) in [(failed, Int32(1)), (ready, 1), ("", 0), (#"{"state":"learning","message":"busy"}"#, 0)] {
        do {
            _ = try LearningStore.report(Data(json.utf8), exitCode: code)
            fatalError("Unexpected training success")
        } catch {
            if json == failed { precondition(error.localizedDescription == paused.detail) }
        }
    }
    let result = try LearningStore.report(Data(ready.utf8), exitCode: 0)
    precondition(result.indicator == updated)
    print("Learning progress, held-out decisions, restart recovery and failed worker reports passed.")
}
