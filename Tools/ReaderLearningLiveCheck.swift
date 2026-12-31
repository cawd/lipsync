// xcrun swiftc -swift-version 6 Shared/ReadingWire.swift Mac/SelfImprovement.swift Mac/ReaderProcess.swift Tools/ReaderLearningLiveCheck.swift -o .build/reader-learning-live
// .build/reader-learning-live path/to/manifest.json [--show]
//
// Teach the real reader through the real pipe, using a temporary store.
// The manifest is a list of {"id", "reference"} beside raw <id>.gray mouth
// crops, which stand in for both views. Text is printed only with --show.
import Foundation

private struct Clip: Decodable { let id, reference: String }

private func words(_ text: String) -> [String] {
    text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
}

private func errors(_ reference: [String], _ heard: [String]) -> Int {
    var row = Array(0...heard.count)
    for (i, word) in reference.enumerated() {
        var next = [i + 1]
        for (j, other) in heard.enumerated() {
            next.append(min(row[j] + (word == other ? 0 : 1), row[j + 1] + 1, next[j] + 1))
        }
        row = next
    }
    return row[heard.count]
}

@main struct ReaderLearningLiveCheck {
    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else { fatalError("Usage: reader-learning-live manifest.json [--show]") }
        let manifest = URL(fileURLWithPath: arguments[1])
        let show = arguments.contains("--show")
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: manifest))
        let folder = FileManager.default.temporaryDirectory.appending(path: "lipsync-live-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = folder.appending(path: "Corrections.json")
        let reader = ReaderProcess(corrections: store)
        defer { reader.cancel() }
        try await reader.warmUp()
        let empty = try await reader.corrections()
        precondition(empty.entries.isEmpty && empty.total == 0)

        let side = ReadingWire.cropBytes / 2
        var tried = 0, taught = 0, improved = 0
        for clip in clips where tried < 40 && improved < 3 && taught < 8 {
            let file = manifest.deletingLastPathComponent().appending(path: clip.id + ".gray")
            guard let raw = try? Data(contentsOf: file), raw.count % side == 0,
                  (10...200).contains(raw.count / side) else { continue }
            var frames = Data()
            for start in stride(from: 0, to: raw.count, by: side) {
                frames.append(raw[start..<start + side])
                frames.append(raw[start..<start + side])
            }
            tried += 1
            let reference = words(clip.reference)
            let first = try await reader.transcribeLearning(frames)
            guard let id = first.reading, let confidence = first.confidence else { fatalError("No score") }
            let before = errors(reference, words(first.text))
            guard !first.text.isEmpty else { continue }
            if before == 0 {
                let confirmed = await reader.learn(.confirm, readings: [id]).value
                precondition(confirmed == 0)
                continue
            }
            let learned = await reader.learn(.correct(clip.reference), readings: [id]).value
            guard let learned else { fatalError("Correction was refused") }
            if learned == 0 { continue }
            taught += 1
            let again = await reader.learn(.confirm, readings: [id]).value
            precondition(again == nil, "A reading taught twice")
            let mode = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int
            precondition(mode == 0o600)

            let page = try await reader.corrections()
            precondition(!page.entries.isEmpty && page.total == page.entries.count)
            let second = try await reader.transcribeLearning(frames)
            let after = errors(reference, words(second.text))
            if after < before { improved += 1 }

            // An ordinary request ignores the store.
            let plain = try await reader.transcribe(frames)
            for entry in page.entries { try await reader.removeCorrection(entry.id) }
            let cleared = try await reader.corrections()
            precondition(cleared.entries.isEmpty && cleared.total == 0)
            let third = try await reader.transcribeLearning(frames)
            precondition(third.text == first.text, "Removing corrections did not restore the reading")
            precondition(plain == first.text, "An ordinary reading used corrections")

            print(String(format: "confidence %.2f low %@, learned %d, listed %d, word errors %d -> %d -> %d of %d",
                         confidence, first.low ? "yes" : "no", learned, page.total, before, after,
                         errors(reference, words(third.text)), reference.count))
            if show {
                print("  heard:     \(first.text)\n  reference: \(clip.reference)\n  reread:    \(second.text)")
                for entry in page.entries { print("  entry:     \"\(entry.heard)\" -> \"\(entry.corrected)\"") }
            }
        }
        precondition(taught > 0, "No misread clip found")
        precondition(improved > 0, "No correction changed a reread")
        try await reader.clearCorrections()
        print("Live learning: \(improved) of \(taught) corrections improved the reread. Listing and removal passed.")
    }
}
