import UIKit
import LipSyncShared

final class KeyboardViewController: UIInputViewController {
    private struct Request {
        let id = UUID()
        let cursor: Cursor
        let started = Date()
        var finished: Date?
    }

    private let panel = KeyboardView()
    private lazy var keyboardHeight = panel.heightAnchor.constraint(equalToConstant: 192)
    private var vocabulary: VocabularyPicker?
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private var ipc: SharedIPC?
    private var observer: AnyObject?
    private var poll: Timer?
    private var session: SessionStatus?
    private var pending: Request?
    private var edit: KeyboardEdit?
    private var message: String?
    private var startOnRelease = false
    private var stopRequested: Date?
    private var visible = false

    private var phase: SessionPhase {
        guard let session, session.isFresh else { return .off }
        return session.phase
    }

    private var cursor: Cursor? {
        let proxy = textDocumentProxy
        guard proxy.isSecureTextEntry != true else { return nil }
        return Cursor(document: proxy.documentIdentifier, before: proxy.documentContextBeforeInput,
                      after: proxy.documentContextAfterInput, hasText: proxy.hasText,
                      secure: false, hasSelection: proxy.selectedText?.isEmpty == false)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        keyboardHeight.priority = .init(999)
        NSLayoutConstraint.activate([
            keyboardHeight,
            panel.topAnchor.constraint(equalTo: view.topAnchor),
            panel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])
        view.backgroundColor = .systemBackground
        panel.globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        panel.words.addTarget(self, action: #selector(toggleVocabulary), for: .touchUpInside)
        panel.stop.addTarget(self, action: #selector(stop), for: .touchUpInside)
        panel.undo.addTarget(self, action: #selector(undoInsertion), for: .touchUpInside)
        for button in panel.choices {
            button.addTarget(self, action: #selector(choose(_:)), for: .touchUpInside)
        }
        panel.bar.addTarget(self, action: #selector(press), for: .touchDown)
        panel.bar.addTarget(self, action: #selector(releaseInside), for: .touchUpInside)
        panel.bar.addTarget(self, action: #selector(cancelTouch), for: [.touchCancel, .touchUpOutside])
        panel.bar.activate = { [weak self] in
            guard let self else { return }
            if self.pending != nil || self.phase == .off || self.phase == .failed {
                self.startOnRelease = self.pending == nil
                self.releaseInside()
            } else {
                self.press()
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        panel.globe.isHidden = !needsInputModeSwitchKey
        refresh()
        poll?.invalidate()
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
        closeVocabulary()
        cancelRequest()
        startOnRelease = false
        poll?.invalidate()
        poll = nil
        observer = nil
        ipc = nil
        session = nil
        stopRequested = nil
        edit = nil
        message = nil
        // Clear rendered candidate text too, including if the extension is reused.
        panel.render(status: "LipSync", active: false, hint: "", bar: "Start", enabled: false)
    }

    override func textDidChange(_ textInput: UITextInput?) { checkCursor() }
    override func selectionDidChange(_ textInput: UITextInput?) { checkCursor() }

    @objc private func toggleVocabulary() {
        defer { render() }
        if vocabulary != nil { closeVocabulary(); return }
        guard visible, pending == nil, stopRequested == nil, hasFullAccess,
              textDocumentProxy.isSecureTextEntry != true else { return }
        do {
            let saved = try KeyboardVocabulary().load()
            let picker = VocabularyPicker(document: textDocumentProxy.documentIdentifier, saved: saved)
            picker.translatesAutoresizingMaskIntoConstraints = false
            picker.preview.addTarget(self, action: #selector(previewWords), for: .touchUpInside)
            picker.save.addTarget(self, action: #selector(saveWords), for: .touchUpInside)
            vocabulary = picker
            panel.managingWords = true
            panel.addSubview(picker)
            keyboardHeight.constant = traitCollection.verticalSizeClass == .compact ? 208 : 304
            NSLayoutConstraint.activate([
                picker.leadingAnchor.constraint(equalTo: panel.layoutMarginsGuide.leadingAnchor),
                picker.trailingAnchor.constraint(equalTo: panel.layoutMarginsGuide.trailingAnchor),
                picker.topAnchor.constraint(equalTo: panel.words.bottomAnchor),
                picker.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -6)
            ])
        } catch {
            edit = nil
            message = "Can’t open vocabulary. Check keyboard Full Access."
        }
    }

    private func closeVocabulary() {
        guard let vocabulary else { return }
        vocabulary.removeFromSuperview()
        self.vocabulary = nil
        keyboardHeight.constant = 192
        panel.managingWords = false
    }

    private func isCurrent(_ picker: VocabularyPicker) -> Bool {
        visible && vocabulary === picker && hasFullAccess && textDocumentProxy.isSecureTextEntry != true
            && textDocumentProxy.documentIdentifier == picker.document
    }

    @objc private func previewWords() {
        guard let picker = vocabulary, isCurrent(picker), picker.preview.isEnabled else { return }
        picker.preview.isEnabled = false
        picker.preview.setTitle("Loading…", for: .normal)
        requestSupplementaryLexicon { [weak self, weak picker] lexicon in
            DispatchQueue.main.async {
                guard let self, let picker, self.isCurrent(picker) else { return }
                // Show only the expansion. Never retain shortcut triggers.
                let words = lexicon.entries.compactMap { KeyboardVocabulary.normalized($0.documentText) }
                picker.display(words)
            }
        }
    }

    @objc private func saveWords() {
        guard let picker = vocabulary, isCurrent(picker), picker.selection.changed else { return }
        do {
            let words = try KeyboardVocabulary().update(picker.selection.apply(to:))
            closeVocabulary()
            message = words.isEmpty ? "Vocabulary cleared." : "Vocabulary saved on this iPhone."
            haptic.impactOccurred()
            render()
        } catch {
            picker.showError(error.localizedDescription)
        }
    }

    private func checkCursor() {
        guard visible else { return }
        if let pending, pending.cursor != cursor {
            cancelRequest()
            message = "The cursor moved. Hold again to retry."
        }
        if let edit, !edit.canRevert(at: cursor) { self.edit = nil }
        render()
    }

    private func refresh() {
        guard visible else { return }
        guard hasFullAccess else {
            cancelRequest()
            observer = nil
            ipc = nil
            session = nil
            edit = nil
            render()
            return
        }
        defer { render() }
        do {
            if ipc == nil {
                let mailbox = try SharedIPC()
                ipc = mailbox
                observer = mailbox.observe { [weak self] in self?.refresh() }
            }
            guard let ipc else { return }
            let previous = phase
            session = try ipc.status()
            if phase == .ready && previous == .off { message = nil }
            if let stopRequested, phase == .off || phase == .failed || stopRequested.timeIntervalSinceNow < -6 {
                self.stopRequested = nil
            }
            guard let request = pending else { return }
            guard request.cursor == cursor else {
                cancelRequest()
                message = "The cursor moved. Hold again to retry."
                return
            }
            if let result = try ipc.takeTranscript(for: request.id) {
                pending = nil
                insert(result, for: request)
            } else if phase == .off || phase == .failed {
                cancelRequest()
                message = session?.message ?? "Reopen LipSync to restart the camera."
            } else if let finished = request.finished {
                if finished.timeIntervalSinceNow < -60 {
                    cancelRequest()
                    message = "No response. Check the server in LipSync."
                }
            } else if request.started.timeIntervalSinceNow <= -15 {
                finish()
            }
        } catch {
            cancelRequest()
            session = nil
            stopRequested = nil
            message = "Can’t reach LipSync. Check Full Access and reopen the app."
        }
    }

    @objc private func press() {
        guard visible, vocabulary == nil, pending == nil, stopRequested == nil, hasFullAccess, let ipc else { return }
        startOnRelease = phase == .off || phase == .failed
        guard phase == .ready else { return }
        guard let cursor else {
            message = "Place the cursor in an editable field without selecting text."
            edit = nil
            render()
            return
        }
        let request = Request(cursor: cursor)
        do {
            let context = session?.includeContext == true ? cursor.before : ""
            try ipc.send(.init(kind: .begin, requestID: request.id, context: context))
            pending = request
            message = nil
            edit = nil
            haptic.impactOccurred()
        } catch {
            message = "Capture could not start. Please try again."
        }
        render()
    }

    @objc private func releaseInside() {
        defer { startOnRelease = false }
        if pending != nil {
            finish()
        } else if startOnRelease, phase == .off || phase == .failed {
            // iOS does not guarantee URL opening from a keyboard. Show the
            // manual path immediately, even if the system never calls back.
            message = "Open LipSync, tap Start, then switch back here."
            edit = nil
            haptic.impactOccurred()
            render()
            if let url = URL(string: "lipsync://start") {
                extensionContext?.open(url, completionHandler: nil)
            }
        }
    }

    private func finish() {
        guard let request = pending, request.finished == nil, let ipc else { return }
        do {
            try ipc.send(.init(kind: .finish, requestID: request.id))
            pending?.finished = Date()
            haptic.impactOccurred()
        } catch {
            cancelRequest()
            message = "Could not finish capture. Please try again."
        }
        render()
    }

    @objc private func cancelTouch() {
        startOnRelease = false
        guard let pending, pending.finished == nil else { return }
        cancelRequest()
        haptic.impactOccurred()
        message = "Capture canceled."
        render()
    }

    private func cancelRequest() {
        guard let request = pending else { return }
        pending = nil
        try? ipc?.send(.init(kind: .cancel, requestID: request.id))
    }

    @objc private func stop() {
        guard let ipc else { return }
        let id = pending?.id ?? session?.requestID ?? UUID()
        pending = nil
        startOnRelease = false
        do {
            try ipc.send(.init(kind: .stop, requestID: id))
            stopRequested = Date()
            message = nil
            haptic.impactOccurred()
        } catch {
            message = "Close Picture in Picture or stop the camera in LipSync."
        }
        render()
    }

    private func insert(_ result: Transcript, for request: Request) {
        guard visible, request.id == result.requestID, request.cursor == cursor else { return }
        if let error = result.error {
            message = error
            return
        }
        guard let insertion = KeyboardEdit(at: request.cursor, phrase: result.text,
                                            alternatives: result.alternatives) else {
            message = "No usable text. Try a shorter phrase."
            return
        }
        textDocumentProxy.insertText(insertion.insertion)
        edit = insertion
        message = nil
        haptic.impactOccurred()
    }

    @objc private func choose(_ sender: UIButton) {
        guard let replacement = edit?.choosing(sender.tag) else { return }
        replaceLast(with: replacement)
    }

    @objc private func undoInsertion() { replaceLast(with: nil) }

    private func replaceLast(with replacement: KeyboardEdit?) {
        guard visible, let previous = edit else { return }
        defer { render() }
        edit = nil
        guard previous.canRevert(at: cursor) else {
            message = "Text changed. Your message was left untouched."
            return
        }
        let proxy = textDocumentProxy
        for _ in previous.insertion { proxy.deleteBackward() }
        if let replacement {
            proxy.insertText(replacement.insertion)
            edit = replacement
        }
        haptic.impactOccurred()
    }

    private func render() {
        guard visible else { return }
        if let vocabulary, !isCurrent(vocabulary) { closeVocabulary() }
        panel.words.isHidden = vocabulary == nil && (!hasFullAccess || ipc == nil || pending != nil || stopRequested != nil)
        if !hasFullAccess {
            panel.render(status: "LipSync", active: false,
                         hint: "In Settings → General → Keyboard → Keyboards → LipSync, turn on Allow Full Access.",
                         bar: "Full Access required", enabled: false)
        } else if ipc == nil {
            panel.render(status: "Unavailable", active: false,
                         hint: "Open LipSync to check the App Group configuration.", bar: "Start", enabled: false)
        } else if stopRequested != nil {
            panel.render(status: "Stopping", active: false, hint: "", bar: "Stopping…", enabled: false)
        } else if let request = pending {
            let draft = session?.livePreview(for: request.id)
            if request.finished == nil {
                let seconds = max(0, 15 - Int(-request.started.timeIntervalSinceNow))
                let title = draft == nil ? "Recording" : "Live draft"
                panel.render(status: "\(title) · \(seconds)s left", active: true,
                             hint: "Slide off the bar to cancel.", bar: "Release to insert", enabled: true,
                             recording: true, preview: draft)
            } else {
                panel.render(status: draft == nil ? "Reading lips" : "Finalizing draft", active: true,
                             hint: "Keep the cursor here.", bar: "Decoding…", enabled: false, preview: draft)
            }
        } else {
            switch phase {
            case .off, .failed:
                panel.render(status: "Camera off", active: false,
                             hint: message ?? session?.message ?? "Start a camera session in LipSync.",
                             bar: "Start", enabled: true, edit: edit)
            case .starting, .recording, .decoding:
                panel.render(status: phase == .starting ? "Starting" : "Camera in use", active: true,
                             hint: message ?? session?.message ?? "Waiting for LipSync…",
                             bar: "Please wait", enabled: false, edit: edit)
            case .ready:
                let title = edit == nil ? "Ready" : (session?.message ?? "Ready")
                panel.render(status: title, active: true,
                             hint: message ?? session?.message ?? "Mouth a phrase. Release to insert.",
                             bar: "Hold to mouth", enabled: true, edit: edit)
            }
        }
    }
}
