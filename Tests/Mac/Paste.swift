import AppKit

/// Never use the user's clipboard or send keys to their application during tests.
@MainActor
func checkInsertion() {
    _ = NSApplication.shared
    checkDestinations()
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let text = "My name is Parker Smith."
    precondition(TextDestination.valid(text))
    for invalid in ["", "    ", "test\n", "\r", "\t", "\u{F700}"] {
        precondition(!TextDestination.valid(invalid))
    }
    let rich = NSPasteboardItem()
    rich.setString("Original", forType: .string)
    rich.setData(Data([1,2,3]), forType: .init("test.extra"))
    precondition(board.writeObjects([rich]))
    guard let staged = TemporaryPaste(text, board: board) else { fatalError("Cannot stage paste") }
    let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 60))
    editor.string = "Hello.  Welcome!"
    editor.setSelectedRange(NSRange(location: 7, length: 0))
    precondition(editor.readSelection(from: board, type: .string))
    precondition(editor.string == "Hello. My name is Parker Smith. Welcome!")
    staged.restore()
    precondition(board.string(forType: .string) == "Original")
    precondition(board.data(forType: .init("test.extra")) == Data([1,2,3]))
    let delayed = TemporaryPaste(text, board: board, trackRead: true)!
    precondition(delayed.awaitingRead)
    precondition(board.string(forType: .string) == text && !delayed.awaitingRead)
    delayed.restore()
    precondition(board.string(forType: .string) == "Original")
    let competing = TemporaryPaste(text, board: board)!
    board.clearContents()
    board.setString("Newer", forType: .string)
    competing.restore()
    precondition(board.string(forType: .string) == "Newer")
    board.clearContents()
    let empty = TemporaryPaste(text, board: board)!
    empty.restore()
    precondition(board.string(forType: .string) == nil)

    let weirdType = NSPasteboard.PasteboardType("com.example.private-binary")
    let binary = NSPasteboardItem()
    let plain = NSPasteboardItem()
    binary.setData(Data([0, 255, 0, 22]), forType: weirdType)
    plain.setString("second", forType: .string)
    precondition(board.writeObjects([binary, plain]))
    let first = TemporaryPaste("first", board: board)!
    let second = TemporaryPaste("next", board: board)!
    first.restore()
    precondition(board.string(forType: .string) == "next")
    second.restore()
    let restored = board.pasteboardItems!
    precondition(restored.count == 2 && restored[0].data(forType: weirdType) == Data([0, 255, 0, 22]))
    precondition(restored[1].string(forType: .string) == "second")

    board.clearContents()
    let promised = NSPasteboardItem()
    promised.setData(Data(), forType: .init("com.apple.pasteboard.promised-file-url"))
    precondition(board.writeObjects([promised]))
    let count = board.changeCount
    precondition(TemporaryPaste("leave it alone", board: board) == nil && board.changeCount == count)
    print("Disposable editor, rapid clipboard restore, unusual formats, file promises and competing copies passed.")
}

@MainActor
private func checkDestinations() {
    func caret(_ location: Int, _ count: Int?, address: Bool = false) -> PasteSelection {
        PasteSelection(range: NSRange(location: location, length: 0), count: count,
                       address: address, host: .chromium)!
    }
    let first = caret(0, 0)
    precondition(caret(4, 4).follows(first, inserted: "Hi👋"))
    precondition(caret(7, 7).follows(caret(4, 4), inserted: " ok"))
    precondition(!caret(6, 7).follows(caret(4, 4), inserted: " ok"))
    precondition(!caret(7, 7).follows(caret(4, 5), inserted: " ok"))
    precondition(!caret(7, 7).follows(caret(4, nil), inserted: " ok"))
    precondition(!caret(4, 4, address: true).follows(first, inserted: "test"))
    precondition(!caret(4, 4).follows(caret(0, 0, address: true), inserted: "test"))
    precondition(!caret(4, 4).follows(first, inserted: "other"))
    let helium = PasteHost(bundleID: "net.imput.helium")
    precondition(helium == .chromium)
    precondition(PasteHost(bundleID: "com.t3tools.t3code") == .t3)
    precondition(PasteHost(bundleID: "app.test", electron: true) == .electron)
    precondition(PasteHost(bundleID: "net.imput.helium.helper") == .native)
    let labels = ["Address and search bar", "Search Google or type a URL. Press up or down arrow for auto completions."]
    precondition(helium.addressField(role: "AXTextField", ancestors: ["AXGroup", "AXWindow"], labels: labels))
    precondition(helium.addressField(role: "AXComboBox", ancestors: ["AXToolbar", "AXWindow"], labels: [labels[1]]))
    precondition(!helium.addressField(role: "AXTextField", ancestors: ["AXToolbar"], labels: ["Find in page"]))
    precondition(!helium.addressField(role: "AXTextField", ancestors: ["AXWebArea", "AXWindow"], labels: labels))
    precondition(!helium.addressField(role: "AXTextArea", ancestors: ["AXWindow"], labels: labels))
    precondition(!PasteHost.t3.addressField(role: "AXTextField", ancestors: ["AXToolbar"], labels: labels))

    let start = NSRange(location: 0, length: 0)
    let selected = NSRange(location: 0, length: 21)
    let bar = PasteSelection(range: nil, count: nil, address: true, host: helium)!
    precondition(bar.matches(PasteSelection(range: start, count: 0, address: true, host: helium)!))
    for location in [-1, NSNotFound] {
        let unavailable = NSRange(location: location, length: 0)
        precondition(PasteSelection(range: unavailable, count: 0, address: true, host: helium)?.range == start)
        precondition(PasteSelection(range: unavailable, count: 0, address: false, host: helium) == nil)
    }
    let selectedURL = PasteSelection(range: selected, count: 21, address: true, host: helium)!
    precondition(selectedURL.matches(selectedURL))
    precondition(!bar.matches(selectedURL) && !selectedURL.matches(bar))
    precondition(PasteSelection(range: selected, count: 22, address: true, host: helium) == nil)
    precondition(PasteSelection(range: selected, count: 21, address: false, host: helium) == nil)
    precondition(PasteSelection(range: selected, count: 21, address: true, host: .t3) == nil)
    precondition(PasteSelection(range: nil, count: nil, address: false, host: .native) == nil)
    let lazy = PasteSelection(range: nil, count: nil, address: false, host: helium)!
    let known = PasteSelection(range: start, count: 3, address: false, host: helium)!
    precondition(lazy.matches(known) && !known.matches(lazy) && !lazy.matches(selectedURL))
    precondition(!known.matches(PasteSelection(range: start, count: 4, address: false, host: helium)!))
    precondition(!known.matches(PasteSelection(range: NSRange(location: 1, length: 0), count: 3,
                                              address: false, host: helium)!))
    let phrase = String(repeating: "a", count: 19) + "👨‍👩‍👧‍👦 hello" + String(repeating: "b", count: 32)
    precondition(TextDestination.unicodeEvents("don't send\r") == nil)
    var restored = ""
    for (index, event) in TextDestination.unicodeEvents(phrase)!.enumerated() {
        precondition(event.type == (index.isMultiple(of: 2) ? .keyDown : .keyUp))
        precondition(event.flags.isEmpty && event.getIntegerValueField(.keyboardEventKeycode) == 0)
        var units = Array(repeating: UInt16(0), count: 24)
        var count = 0
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &count, unicodeString: &units)
        precondition((1...20).contains(count))
        if index.isMultiple(of: 2) { restored += String(decoding: units.prefix(count), as: UTF16.self) }
    }
    precondition(phrase == restored)
    print("Helium empty omnibox, selected URL, web editor, changed caret and non-posting Unicode checks passed.")
}
