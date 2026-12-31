import Foundation
import Testing
@testable import LipSyncDecoding

struct OnDeviceTests {
    @Test func savedPhrasesStayLocalAndOverrideCleanup() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("phrases.json")
        let store = LocalPhrases(url: url)
        let raw = DecodeResult(text: "Call mark back.", alternatives: ["Call me back"], mock: false)
        let initial = await store.apply(to: raw)
        #expect(initial.original == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try await store.save(original: "call mark back", phrase: "Call Max back.")
        let reread = LocalPhrases(url: url)
        let updated = await reread.apply(to: raw)
        #expect(updated.text == "Call Max back.")
        #expect(updated.original == raw.text)
        #expect(updated.alternatives.first == raw.text)
        let cleaned = await LocalCleanup.clean(updated, context: "")
        #expect(cleaned.text == updated.text)
        try await reread.save(original: raw.text, phrase: "Call Mark back.")
        let changed = await store.apply(to: raw)
        #expect(changed.text == "Call Mark back.")
        #expect(changed.alternatives == ["Call me back"])
    }

    @Test(.enabled(if: !LocalCleanup.isAvailable)) func noLanguageModelStillRemovesObviousStutters() async {
        let input = DecodeResult(text: "On the the way", alternatives: [], mock: false)
        let output = await LocalCleanup.clean(input, context: "")
        #expect(output.text == "On the way")
        #expect(output.alternatives == [input.text])
    }

    @Test func missingModelDoesNotFallBackToNetwork() async throws {
        let decoder = CoreMLDecoder(modelURL: nil, rankerURL: nil, vocabularyURL: nil)
        let sample = MouthClip(frames: Array(repeating: Data(count: MouthClip.frameSize), count: 25))
        do {
            _ = try await decoder.decode(sample, context: "")
            Issue.record("Unexpected response from missing decoder")
        } catch DecodeError.modelUnavailable {}
    }

    #if os(macOS)
    @Test func changedCleanupRespectsSavedPhrasesExactlyOnce() async throws {
        let fixture = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let entries = ["on the way": "On the way to HQ", "on the way to hq": "Do not cascade",
                       "can you back it": "Can you back it up?"]
        try JSONEncoder().encode(entries).write(to: fixture, options: .withoutOverwriting)
        let reader = CoreMLDecoder(modelURL: nil, rankerURL: nil, vocabularyURL: nil,
                                   phrases: LocalPhrases(url: fixture))
        let raw = DecodeResult(text: "On the the way", alternatives: [], mock: false)
        let cleaned = await LocalCleanup.choose(raw, context: "") { _ in "" }
        let saved = await reader.presentHold(raw, cleaned: cleaned)
        #expect(saved.text == "On the way to HQ")
        #expect(saved.original == "On the way")
        #expect(saved.alternatives.first == "On the way")
        let protected = await reader.presentHold(saved, cleaned: saved)
        #expect(protected.text == saved.text)

        let first = DecodeResult(text: "Can you pack it", alternatives: ["Can you back it"], mock: false)
        let alternate = await LocalCleanup.choose(first, context: "") { _ in "B?" }
        let corrected = await reader.presentHold(first, cleaned: alternate)
        #expect(corrected.text == "Can you back it up?")
        #expect(corrected.original == "Can you back it?")

        let other = DecodeResult(text: "I i think so", alternatives: [], mock: false)
        let shorter = await LocalCleanup.choose(other, context: "") { _ in "" }
        let unchanged = await reader.presentHold(other, cleaned: shorter)
        #expect(unchanged.text == "I think so")
        #expect(unchanged.original == other.text)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIPSYNC_LOCAL_MODELS"] != nil))
    func localSamplePreviewAndFinal() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["LIPSYNC_LOCAL_MODELS"])
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let decoder = CoreMLDecoder(modelURL: root.appendingPathComponent("LipReader.mlmodelc"),
                                     rankerURL: root.appendingPathComponent("LipRanker.mlmodelc"),
                                     vocabularyURL: URL(fileURLWithPath: "server/models/tokens.json"))
        let clip = try MouthClip.sample(at: URL(fileURLWithPath: "server/vendor/auto_avsr/doc/cropped.gif"))
        for count in [35, 74, 75] {
            let partial = try await decoder.preview(MouthClip(frames: Array(clip.frames.prefix(count))))
            #expect(partial?.isEmpty == false)
        }
        let result = try await decoder.decode(clip, context: "")
        #expect(!result.text.isEmpty && !result.mock)
        #expect(Set(result.alternatives).count == 2)
    }
    #endif
}

#if os(macOS)
extension OnDeviceTests {
    @Test func editingSuggestionNeverChangesInsertedTextOrOverridesSavedCorrections() async {
        let reader = CoreMLDecoder(modelURL: nil, rankerURL: nil, vocabularyURL: nil,
            phrases: LocalPhrases(url: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let raw = DecodeResult(text: "i will send it later", alternatives: ["Send it now","Other"], mock: false)
        let final = await reader.presentHold(raw, cleaned: raw, suggestion: "Send it tomorrow")
        #expect(final.text == "I will send it later")
        #expect(final.original == nil)
        #expect(final.alternatives == ["Send it tomorrow","Send it now"])
        let duplicate = await reader.presentHold(raw, cleaned: raw, suggestion: "I WILL send it later!")
        #expect(duplicate.alternatives == raw.alternatives)
        let corrected = DecodeResult(text: "Send it now", alternatives: [], mock: false, original: raw.text)
        let protected = await reader.presentHold(corrected, cleaned: raw, suggestion: "Send it tomorrow")
        #expect(protected.text == corrected.text)
        #expect(protected.alternatives.isEmpty)
    }
}
#endif
