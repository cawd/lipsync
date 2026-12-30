import Foundation
import Testing
@testable import KeyboardEditing

struct KeyboardEditingTests {
    private let document = UUID()

    private func cursor(_ before: String?, _ after: String? = nil, id: UUID? = nil,
                        hasText: Bool = true, secure: Bool = false, selected: Bool = false) -> Cursor? {
        Cursor(document: id ?? document, before: before, after: after,
               hasText: hasText, secure: secure, hasSelection: selected)
    }

    @Test func sensitiveAndUnobservableCursorsAreRejected() {
        #expect(cursor("secret", secure: true) == nil)
        #expect(cursor("replace", selected: true) == nil)
        #expect(cursor(nil) == nil)
        #expect(cursor(nil, hasText: false) != nil)
        #expect(cursor(String(repeating: "a", count: 300) + "b")?.before
                == String(repeating: "a", count: 239) + "b")
    }

    @Test func caretOrFieldChangeInvalidatesPendingInsertion() throws {
        let start = try #require(cursor("Meet", " tonight"))
        #expect(start != cursor("Meet", " tonight", id: UUID()))
        #expect(start != cursor("Me", "et tonight"))
        #expect(start != cursor("Meet", " tomorrow"))
        #expect(start == cursor("Meet", " tonight"))
    }

    @Test func undoRequiresVisibleMatchingTextAndDocument() throws {
        let start = try #require(cursor("Meet", " tonight"))
        let edit = try #require(KeyboardEdit(at: start, phrase: "me", alternatives: []))
        #expect(edit.insertion == " me")
        #expect(edit.canRevert(at: cursor("Meet me", " tonight")))
        #expect(!edit.canRevert(at: cursor("et me", " tonight")))
        #expect(!edit.canRevert(at: cursor("me", " tonight")))
        #expect(!edit.canRevert(at: cursor("Meet me!", " tonight")))
        #expect(!edit.canRevert(at: cursor("Not me", " tonight")))
        #expect(!edit.canRevert(at: cursor("Meet me", " later")))
        #expect(!edit.canRevert(at: cursor("Meet me", " tonight", id: UUID())))
        #expect(!edit.canRevert(at: nil))
    }

    @Test func alternatesStayReversibleAndBounded() throws {
        let start = try #require(cursor("Hi "))
        let edit = try #require(KeyboardEdit(at: start, phrase: " Kim ",
            alternatives: ["Kim", "  ", " Tim", "Tim", "Jim", "Tom"]))
        #expect(edit.insertion == "Kim")
        #expect(edit.alternatives == ["Tim", "Jim"])
        let replacement = try #require(edit.choosing(1))
        #expect(replacement.insertion == "Jim")
        #expect(replacement.alternatives == ["Kim", "Tim"])
        #expect(replacement.canRevert(at: cursor("Hi Jim")))
        #expect(edit.choosing(2) == nil)
        #expect(KeyboardEdit(at: start, phrase: "  ", alternatives: []) == nil)
        #expect(KeyboardEdit(at: start, phrase: String(repeating: "x", count: 1001), alternatives: []) == nil)
    }

    @Test func returnsDoNotReachTheHost() throws {
        let start = try #require(cursor(nil, hasText: false))
        let edit = try #require(KeyboardEdit(at: start, phrase: "hi\nthere\r\n",
                                            alternatives: ["high\rthere", "hi there"]))
        #expect(edit.insertion == "hi there")
        #expect(edit.alternatives == ["high there"])
    }
}
