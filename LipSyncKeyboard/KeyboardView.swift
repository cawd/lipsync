import UIKit
import LipSyncShared

/// VoiceOver activates a button discretely. Offer start/finish on consecutive
/// activations in addition to the ordinary touch-down / release gesture.
final class CaptureButton: UIButton {
    var activate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        guard isEnabled, let activate else { return false }
        activate()
        return true
    }
}

final class KeyboardView: UIView {
    let globe = UIButton(type: .system)
    let words = UIButton(type: .system)
    var managingWords = false {
        didSet {
            words.setImage(UIImage(systemName: managingWords ? "xmark" : "book.closed"), for: .normal)
            words.accessibilityLabel = managingWords ? "Close vocabulary without saving" : "Vocabulary"
        }
    }
    let stop = UIButton(type: .system)
    let undo = UIButton(type: .system)
    let choices = [UIButton(type: .system), UIButton(type: .system)]
    let bar = CaptureButton()

    private let status = UILabel()
    private let dot = UIImageView()
    private let hint = UILabel()
    private let edits = UIStackView()
    private let chips = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        tintColor = .label

        func configure(_ button: UIButton, symbol: String, label: String) {
            button.setImage(UIImage(systemName: symbol), for: .normal)
            button.accessibilityLabel = label
            let width = button.widthAnchor.constraint(equalToConstant: 44)
            width.priority = .init(999)
            width.isActive = true
        }
        configure(globe, symbol: "globe", label: "Next keyboard")
        configure(words, symbol: "book.closed", label: "Vocabulary")
        let tools = UIStackView(arrangedSubviews: [globe, words])
        configure(stop, symbol: "stop.circle", label: "Stop camera")
        configure(undo, symbol: "arrow.uturn.backward", label: "Undo insertion")

        status.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize,
                                  weight: .semibold)
        status.adjustsFontSizeToFitWidth = true
        dot.preferredSymbolConfiguration = .init(pointSize: 8)
        let heading = UIStackView(arrangedSubviews: [dot, status])
        heading.spacing = 7
        heading.alignment = .center

        hint.textAlignment = .center
        hint.adjustsFontSizeToFitWidth = true
        hint.minimumScaleFactor = 0.75

        chips.distribution = .fillEqually
        chips.spacing = 8
        for (index, button) in choices.enumerated() {
            button.tag = index
            button.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
            button.titleLabel?.lineBreakMode = .byTruncatingTail
            button.backgroundColor = .secondarySystemFill
            button.layer.cornerRadius = 12
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            chips.addArrangedSubview(button)
        }
        edits.spacing = 8
        edits.addArrangedSubview(undo)
        edits.addArrangedSubview(chips)
        edits.addArrangedSubview(UIView()) // Flexible space for an undo-only edit.
        edits.isHidden = true

        bar.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        bar.titleLabel?.adjustsFontSizeToFitWidth = true
        bar.titleLabel?.minimumScaleFactor = 0.7
        bar.layer.cornerCurve = .continuous
        bar.layer.cornerRadius = 20

        for child in [tools, heading, stop, hint, edits, bar] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        let edge = layoutMarginsGuide
        NSLayoutConstraint.activate([
            tools.leadingAnchor.constraint(equalTo: edge.leadingAnchor),
            tools.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            tools.heightAnchor.constraint(equalToConstant: 44),
            stop.trailingAnchor.constraint(equalTo: edge.trailingAnchor),
            stop.topAnchor.constraint(equalTo: tools.topAnchor),
            stop.heightAnchor.constraint(equalTo: tools.heightAnchor),
            heading.centerXAnchor.constraint(equalTo: centerXAnchor),
            heading.centerYAnchor.constraint(equalTo: tools.centerYAnchor),
            heading.leadingAnchor.constraint(greaterThanOrEqualTo: tools.trailingAnchor, constant: 4),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: stop.leadingAnchor, constant: -4),
            edits.leadingAnchor.constraint(equalTo: edge.leadingAnchor),
            edits.trailingAnchor.constraint(equalTo: edge.trailingAnchor),
            edits.topAnchor.constraint(equalTo: tools.bottomAnchor, constant: 2),
            edits.heightAnchor.constraint(equalToConstant: 44),
            hint.leadingAnchor.constraint(equalTo: edits.leadingAnchor),
            hint.trailingAnchor.constraint(equalTo: edits.trailingAnchor),
            hint.topAnchor.constraint(equalTo: edits.topAnchor),
            hint.bottomAnchor.constraint(equalTo: edits.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: edge.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: edge.trailingAnchor),
            bar.topAnchor.constraint(equalTo: edits.bottomAnchor, constant: 12),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)
        ])
    }

    required init?(coder: NSCoder) { fatalError("Programmatic keyboard") }

    func render(status title: String, active: Bool, hint message: String, bar action: String,
                enabled: Bool, recording: Bool = false, edit: KeyboardEdit? = nil, preview: String? = nil) {
        status.text = managingWords ? "Vocabulary" : title
        dot.isHidden = managingWords
        dot.image = UIImage(systemName: active ? "circle.fill" : "circle")
        stop.isHidden = !active
        // Keep the newest words visible as a long provisional phrase grows.
        hint.numberOfLines = preview == nil ? 2 : 1
        hint.lineBreakMode = preview == nil ? .byTruncatingTail : .byTruncatingHead
        hint.font = .preferredFont(forTextStyle: preview == nil ? .footnote : .body)
        hint.textColor = preview == nil ? .secondaryLabel : .label
        hint.text = preview ?? message
        hint.isHidden = managingWords || edit != nil
        edits.isHidden = managingWords || edit == nil
        let suggestions = edit?.alternatives ?? []
        chips.isHidden = suggestions.isEmpty
        edits.arrangedSubviews.last?.isHidden = !suggestions.isEmpty
        for (index, button) in choices.enumerated() {
            let choice = suggestions.indices.contains(index) ? suggestions[index] : nil
            button.isHidden = choice == nil
            button.setTitle(choice.map { "  " + $0 + "  " }, for: .normal)
            button.accessibilityLabel = choice.map { "Replace with " + $0 }
        }
        bar.isHidden = managingWords
        bar.isEnabled = enabled && !managingWords
        bar.setTitle(action, for: .normal)
        bar.accessibilityLabel = recording ? "Finish capture" : action
        bar.setTitleColor(recording ? .label : .systemBackground, for: .normal)
        bar.backgroundColor = recording ? .secondarySystemFill : .label
        bar.alpha = enabled ? 1 : 0.4
    }
}

/// Constructed only while the user manages words. The supplementary lexicon
/// is requested separately, never when the keyboard appears or starts capture.
final class VocabularyPicker: UIView, UITableViewDataSource, UITableViewDelegate {
    let document: UUID
    let preview = UIButton(type: .system)
    let save = UIButton(type: .system)
    private let clear = UIButton(type: .system)
    private let explanation = UILabel()
    private let list = UITableView(frame: .zero, style: .plain)
    private(set) var selection: VocabularySelection

    init(document: UUID, saved: [String]) {
        self.document = document
        selection = VocabularySelection(saved: saved)
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        tintColor = .label
        preview.setTitle("Preview iOS Words", for: .normal)
        clear.setTitle("Clear", for: .normal)
        clear.addTarget(self, action: #selector(removeChecks), for: .touchUpInside)
        clear.accessibilityHint = "Unchecks all entries. Save to remove them."
        save.titleLabel?.font = .boldSystemFont(ofSize: 15)
        preview.titleLabel?.adjustsFontSizeToFitWidth = true
        preview.titleLabel?.minimumScaleFactor = 0.75
        let actions = UIStackView(arrangedSubviews: [preview, UIView(), clear, save])
        actions.spacing = 12
        explanation.textColor = .secondaryLabel
        explanation.font = .preferredFont(forTextStyle: .footnote)
        explanation.numberOfLines = 3
        explanation.adjustsFontSizeToFitWidth = true
        explanation.minimumScaleFactor = 0.8
        explanation.text = "Preview names and text shortcuts from iOS. Only words you check and save go to LipSync on this iPhone."
        list.delegate = self
        list.dataSource = self
        list.rowHeight = 44
        list.register(UITableViewCell.self, forCellReuseIdentifier: "word")
        list.separatorInset = .zero
        let stack = UIStackView(arrangedSubviews: [explanation, actions, list])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            actions.heightAnchor.constraint(equalToConstant: 44)
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic vocabulary picker") }

    private func refresh() {
        clear.isEnabled = !selection.checked.isEmpty
        save.isEnabled = selection.changed
        save.setTitle("Save (\(selection.checked.count))", for: .normal)
    }

    func display(_ suggestions: [String]) {
        let count = selection.rows.count
        selection.preview(suggestions)
        preview.isHidden = true
        explanation.text = selection.rows.count == count
            ? "No new English words were offered. You can add words in the LipSync app."
            : "Check up to 24 entries. Uncheck a saved entry to remove it. Changes stay on this iPhone."
        list.reloadData()
    }

    func showError(_ message: String) { explanation.text = message }

    @objc private func removeChecks() {
        selection.clear()
        list.reloadData()
        refresh()
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        selection.rows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "word", for: indexPath)
        let word = selection.rows[indexPath.row]
        var content = cell.defaultContentConfiguration()
        content.text = word
        content.textProperties.numberOfLines = 2
        content.textProperties.adjustsFontSizeToFitWidth = true
        content.textProperties.minimumScaleFactor = 0.75
        content.directionalLayoutMargins = .zero
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        let checked = selection.checked.contains(word.lowercased())
        cell.accessoryType = checked ? .checkmark : .none
        cell.accessibilityTraits = checked ? [.button, .selected] : .button
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard selection.toggle(indexPath.row, limit: KeyboardVocabulary.limit) else {
            showError("Up to 24 entries can be saved. Uncheck one to add another.")
            return
        }
        tableView.reloadRows(at: [indexPath], with: .none)
        refresh()
    }
}
