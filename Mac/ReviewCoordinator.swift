import AppKit

/// Connects a typed phrase to the prompt beside the pill.
@MainActor
final class ReviewCoordinator {
    private let session: ReadingSession
    private let anchor: () -> NSRect?
    private let attach: (Bool) -> Void
    private var shown: UUID?
    private var answering: UUID?
    private var monitor: Any?
    private var suspendedShortcuts = false

    private lazy var prompt: CorrectionPrompt = {
        let prompt = CorrectionPrompt()
        prompt.awaitsRevision = true
        prompt.pillAnchor = { [weak self] in self?.anchor() }
        prompt.onAttachment = { [weak self] in self?.attach($0) }
        // The edit chord is a global hot key, so the event monitor misses it.
        prompt.onBeginEditing = { [weak self] in
            guard let self, self.shown != nil else { return }
            self.session.extendReview()
        }
        prompt.onMouseDown = { [weak self] secondary in
            CursorInsertion.promptMouseDown(secondary: secondary)
            self?.session.extendReview()
        }
        return prompt
    }()

    /// `attach` keeps the pill on screen for as long as the prompt needs it.
    init(session: ReadingSession, anchor: @escaping () -> NSRect?, attach: @escaping (Bool) -> Void = { _ in }) {
        self.session = session
        self.anchor = anchor
        self.attach = attach
        session.onReview = { [weak self] in self?.present($0) }
        session.onReviewEnded = { [weak self] in self?.close() }
        session.onRevised = { [weak self] id, issue in
            guard let self else { return }
            var seen = false
            if self.answering == id {
                self.answering = nil
                seen = self.prompt.settle(issue: issue)
            }
            // A reading in progress reports this when it ends.
            if let issue, !seen, self.session.phase == .ready {
                self.session.onNotice(self.session.insertionIssue ?? issue, true)
            }
            if let issue, seen {
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                    .announcement: issue, .priority: NSAccessibilityPriorityLevel.high.rawValue
                ])
            }
        }
        // Let the closing panel release the keyboard to the editor.
        session.settleReview = { try? await Task.sleep(for: .milliseconds(80)) }
    }

    func follow(_ frame: NSRect) {
        if shown != nil { prompt.move(anchor: frame) }
    }

    func suspendShortcuts(_ suspended: Bool) {
        suspendedShortcuts = suspended
        if shown != nil { prompt.shortcutsSuspended = suspended }
    }

    private func present(_ review: PhraseReview) {
        guard let frame = anchor() else { return session.answer(review.id, .dismissed) }
        shown = review.id
        answering = nil
        prompt.shortcutsSuspended = suspendedShortcuts
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let window = event.window
            MainActor.assumeIsolated {
                if CorrectionPrompt.owns(window) { self?.session.extendReview() }
            }
            return event
        }
        prompt.present(phrase: review.phrase, anchor: frame) { [weak self] answer in
            guard let self, self.shown == review.id else { return }
            self.answering = review.id
            switch answer {
            case .confirmed: self.session.answer(review.id, .confirmed)
            case .corrected(let text): self.session.answer(review.id, .corrected(text))
            case .dismissed: self.session.answer(review.id, .dismissed)
            case .discarded: self.session.answer(review.id, .discarded)
            }
        }
        if shown == review.id, !prompt.isPresented { session.answer(review.id, .dismissed) }
    }

    private func close() {
        guard shown != nil else { return }
        shown = nil
        if prompt.isPresented { prompt.dismiss() }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
