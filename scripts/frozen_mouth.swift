/// Compile with LipSyncApp/Timeline/MouthActivity.swift. Pass one or more
/// directories of public 88x88 headerless crops. No frame or label output.
import Foundation

@main enum FrozenCheck {
    static func main() throws {
        for (i, path) in CommandLine.arguments.dropFirst().enumerated() {
            let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                .filter { $0.pathExtension == "gray" }
            guard !files.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
            var empty = 0, blocked = 0, still = 0, firstFive = 0, centerFive = 0
            var durations: [Double] = []
            for file in files {
                let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attrs.isRegularFile == true, attrs.isSymbolicLink == false else {
                    throw CocoaError(.fileReadUnknown)
                }
                let bytes = try Data(contentsOf: file)
                let size = 88 * 88
                if bytes.isEmpty { empty += 1; continue }
                guard bytes.count.isMultiple(of: size), bytes.count >= 5 * size else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let frames = stride(from: 0, to: bytes.count, by: size).map { Data(bytes[$0..<($0 + size)]) }
                let time = ProcessInfo.processInfo.systemUptime
                if FrozenMouth.detected(frames) { blocked += 1 }
                durations.append(1e6 * (ProcessInfo.processInfo.systemUptime - time))
                if FrozenMouth.detected(Array(repeating: frames[0], count: frames.count)) { still += 1 }
                if FrozenMouth.detected(Array(frames.prefix(5))) { firstFive += 1 }
                let mid = frames.count / 2
                if FrozenMouth.detected(Array(frames[(mid-2)...(mid+2)])) { centerFive += 1 }
            }
            guard !durations.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            durations.sort()
            print("set", i, "clips", files.count, "empty", empty, "blocked", blocked,
                  "frozen copies rejected", still, "first 5", firstFive, "center 5", centerFive,
                  "median microseconds", durations[durations.count / 2])
        }
    }
}
