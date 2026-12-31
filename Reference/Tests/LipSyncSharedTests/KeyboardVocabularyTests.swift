import Foundation
import Testing
@testable import LipSyncShared

final class KeyboardVocabularyTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: KeyboardVocabulary {
        KeyboardVocabulary(directory: directory, notification: "LipSyncShared.test." + directory.lastPathComponent)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }

    @Test func onlyApprovedEntriesPersistAndClearingRemovesFile() throws {
        let keyboard = store, app = store
        #expect(try app.load().isEmpty)
        try keyboard.save([" Mae   West ", "mae WEST", "O’Neil", "Mary-Jane"])
        #expect(try app.load() == ["Mae West", "O'Neil", "Mary-Jane"])
        try app.update { $0.removeAll { $0 == "O'Neil" } }
        #expect(try keyboard.load() == ["Mae West", "Mary-Jane"])
        try app.save([])
        #expect(try keyboard.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("LipSyncVocabulary/approved.json").path))
    }

    @Test func unsupportedTextAndOverLimitSavesLeavePriorSelectionIntact() throws {
        let db = store
        try db.save(["Chloe"])
        for invalid in ["", "   ", "https://test.com", "Jo@n", "555", "a2", "Áine", "仮名",
                        "two\nlines", "tab\there", "-bad", "bad--word", "bad'", "a b c d e f g",
                        String(repeating: "A", count: 65)] {
            #expect(KeyboardVocabulary.normalized(invalid) == nil)
            #expect(throws: Error.self) { try db.save(["OK", invalid]) }
        }
        #expect(KeyboardVocabulary.normalized(String(repeating: "A", count: 64)) != nil)
        #expect(KeyboardVocabulary.normalized("a b c d e f") != nil)
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)
        #expect(throws: Error.self) { try db.save(alphabet) }
        #expect(try db.load() == ["Chloe"])
        try db.save(Array(alphabet.prefix(24)))
        #expect(try db.load().count == 24)
    }

    @Test func atomicUpdatesKeepEditsFromBothClients() throws {
        let clients = [store, store]
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            do {
                for name in (i == 0 ? ["Ava", "Ben", "Cam"] : ["Dee", "Eve", "Finn"]) {
                    try clients[i].update { $0.append(name) }
                }
            } catch { Issue.record(error) }
        }
        #expect(try store.load().sorted() == ["Ava", "Ben", "Cam", "Dee", "Eve", "Finn"])
    }

    @MainActor @Test func changesWakeTheOtherClient() async throws {
        let app = store, keyboard = store
        var changed = false
        let token = app.observe {
            #expect(Thread.isMainThread)
            changed = true
        }
        defer { withExtendedLifetime(token) {} }
        try keyboard.save(["Jo"])
        let deadline = ContinuousClock.now + .seconds(2)
        while !changed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(changed)
    }
}
