import SwiftUI
import AppKit

@MainActor
final class Practice: ObservableObject {
    weak var window: NSWindow?
    let store = try? PracticeStore()
    var visible = false
    var focused: Bool { visible && window?.isKeyWindow == true }
    @Published private(set) var session = 0
    @Published private(set) var index = 0
    @Published private(set) var phase = Phase.idle
    @Published private(set) var error: String?
    enum Phase { case idle, starting, ready, saving }
    @Published var extended = false
    private let camera: MacCamera
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?

    init(camera: MacCamera) {
        self.camera = camera
        guard let store else { return }
        for i in store.sessions.indices {
            session = i
            index = store.completed(i)
            if index < store.sessions[i].count { break }
        }
    }

    var short: Bool { session == 0 && index <= PracticeStore.shortSession && !extended }
    var count: Int { short ? PracticeStore.shortSession : PracticeStore.sizes[session] }
    var complete: Bool { index == count }

    func nextSession() {
        guard !short, complete, session < 3, phase == .idle, let store else { return }
        session += 1
        index = store.completed(session)
        error = nil
    }

    func press() {
        guard focused, phase == .idle, !complete, store != nil else { return }
        phase = .starting
        error = nil
        work = Task {
            do {
                try await camera.begin(practice: true)
                try Task.checkCancellation()
                timeout = Task {
                    try? await Task.sleep(for: .seconds(15))
                    if !Task.isCancelled { release() }
                }
                while !Task.isCancelled {
                    let tracking = await camera.tracking()
                    try Task.checkCancellation()
                    phase = tracking == nil ? .starting : .ready
                    try await Task.sleep(for: .milliseconds(60))
                }
            } catch {
                guard !Task.isCancelled else { return }
                phase = .idle
                self.error = error.localizedDescription
            }
        }
    }

    func release() {
        guard phase == .ready || phase == .starting, let store else { return }
        work?.cancel()
        timeout?.cancel()
        phase = .saving
        work = Task {
            let attempt = await camera.finishPractice()
            do {
                try await Task.detached(priority: .userInitiated) { [session, index] in
                    try store.save(attempt, session: session, index: index)
                }.value
                if let issue = attempt.issue { error = issue }
                else { index += 1 }
            } catch {
                self.error = "Couldn’t save this take. Check the space on your Mac and try again."
            }
            phase = .idle
        }
    }

    func finishBeforeQuit() async -> Bool {
        if phase == .ready { release() }
        if phase == .saving {
            await work?.value
            return error == nil
        }
        return true
    }

    func cancel() {
        guard phase == .ready || phase == .starting else { return }
        work?.cancel()
        timeout?.cancel()
        camera.cancel()
        phase = .idle
    }

    func redo() {
        guard phase == .idle, index > 0, let store else { return }
        do {
            try store.setAside(session: session, index: index - 1)
            index -= 1
            error = nil
        } catch { self.error = "Couldn’t set aside the last take." }
    }
}

struct PracticePane: View {
    @AppStorage("smoothFinalCrop") private var smoothFinalCrop = false
    @ObservedObject var practice: Practice
    @ObservedObject var shortcut: ShortcutController

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                HStack {
                    Text(practice.short ? "Quick practice · Optional" : "Extended practice · Session \(practice.session + 1) of 4")
                    Spacer()
                    Text("\(practice.index) / \(practice.count)").monospacedDigit()
                }.foregroundStyle(.secondary)
                ProgressView(value: Double(practice.index), total: Double(practice.count))
                if let store = practice.store {
                    if practice.complete {
                        Image(systemName: "checkmark.circle.fill").font(.largeTitle)
                        Text("Session saved").font(.title.bold())
                        if practice.short {
                            Text("You’re done. Use LipSync as usual and correct a message whenever it gets something wrong.")
                            Button("Try extended practice…") { practice.extended = true }
                                .controlSize(.small)
                        } else if practice.session < 3 {
                            Text("Come back another day or try different lighting.")
                            Button("Next session", action: practice.nextSession)
                        } else {
                            Text("All four sessions are on this Mac. The last two stay separate for evaluation.")
                        }
                    } else {
                        Text(store.sessions[practice.session][practice.index])
                            .font(.system(size: 28, weight: .semibold)).multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 90)
                        Label(status, systemImage: practice.phase == .ready ? "waveform" : "keyboard")
                            .font(.headline).foregroundStyle(Color(nsColor: .textBackgroundColor))
                            .padding(.vertical, 11).padding(.horizontal, 22).background(Color.primary, in: Capsule())
                        Text("Wait for “Mouth now”, silently mouth the sentence, then release. Each take saves automatically. You can stop here and resume anytime.")
                    }
                    if let error = practice.error { Text(error).fontWeight(.medium) }
                    if practice.index > 0 {
                        Button("Redo last take", action: practice.redo).disabled(practice.phase != .idle)
                    }
                    Divider()
                    Toggle(isOn: $smoothFinalCrop) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Stabilize mouth tracking").fontWeight(.medium)
                            Text("Experimental · Applies to the final transcript only. Live previews and practice recordings stay unchanged.")
                                .font(.callout).foregroundStyle(.secondary)
                        }.multilineTextAlignment(.leading)
                    }.toggleStyle(.switch).controlSize(.small)
                    Text("Practice keeps grayscale mouth crops and landmarks on this Mac, including missed takes. No sound, full video or automatic uploads. Nothing is inserted.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Practice prompts are unavailable. Rebuild LipSync with the prompts included.")
                }
            }.multilineTextAlignment(.center).padding(26).frame(maxWidth: 630).frame(maxWidth: .infinity)
        }
        .onAppear { practice.visible = true }
        .onDisappear { practice.visible = false; practice.cancel() }
    }

    private var status: String {
        switch practice.phase {
        case .idle: "Hold " + shortcut.label
        case .starting: "Face the camera…"
        case .ready: "Mouth now"
        case .saving: "Saving…"
        }
    }
}
