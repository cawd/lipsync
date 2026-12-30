import Foundation

/// The Safari server pipes completed hypotheses to this private child process.
/// Drafts, video, and authentication credentials never enter the prompt.
@main
struct LocalCleanupCLI {
    static func main() async {
        if CommandLine.arguments.contains("--available") {
            exit(LocalCleanup.isAvailable ? 0 : 1)
        }
        LocalCleanup.warmUp()
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        while let line = readLine() {
            var reply = Data("null".utf8)
            if let input = try? decoder.decode(DecodeResult.self, from: Data(line.utf8)) {
                let result = await LocalCleanup.clean(input, context: "")
                reply = (try? encoder.encode(result)) ?? reply
            }
            reply.append(10)
            do { try FileHandle.standardOutput.write(contentsOf: reply) } catch { return }
            LocalCleanup.warmUp()
        }
    }
}
