import Testing
@testable import KeyboardEditing

struct VocabularySelectionTests {
    @Test func previewDoesNotAuthorizeWords() {
        var list = VocabularySelection(saved: [])
        list.preview(["Blue", "Apple", "blue"])
        #expect(list.rows == ["Apple", "Blue"])
        #expect(list.checked.isEmpty)
        #expect(!list.changed)
        var persisted: [String] = []
        list.apply(to: &persisted)
        #expect(persisted.isEmpty)
        let accepted = list.toggle(1, limit: 1)
        let excess = list.toggle(0, limit: 1)
        #expect(accepted && !excess)
        list.apply(to: &persisted)
        #expect(persisted == ["Blue"])
    }

    @Test func explicitRemovalsAndAdditionsPreserveConcurrentAppEdits() {
        var list = VocabularySelection(saved: ["Parker", "Kim"])
        list.preview(["parker", "Jim"])
        #expect(list.rows == ["Parker", "Kim", "Jim"])
        let removed = list.toggle(0, limit: 24)
        let added = list.toggle(2, limit: 24)
        #expect(removed && added)
        var persisted = ["Parker", "Added Elsewhere"]
        list.apply(to: &persisted)
        #expect(persisted == ["Added Elsewhere", "Jim"])
        var removal = VocabularySelection(saved: persisted)
        removal.clear()
        removal.apply(to: &persisted)
        #expect(persisted.isEmpty)
    }
}
