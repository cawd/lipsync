import Foundation
import Testing
@testable import LipSyncDecoding

struct DecodingTests {
    private let frame = Data(repeating: 0x81, count: 88 * 88)

    @Test func clipLimits() throws {
        for count in [4, 376] {
            #expect(throws: DecodeError.self) {
                try MouthClip(frames: Array(repeating: frame, count: count)).validate()
            }
        }
        var frames = Array(repeating: frame, count: 5)
        try MouthClip(frames: frames, audio: Data(count: 6400)).validate()
        #expect(throws: DecodeError.self) { try MouthClip(frames: frames, audio: Data(count: 3)).validate() }
        frames[1].removeLast()
        #expect(throws: DecodeError.self) { try MouthClip(frames: frames).validate() }
    }

    @Test func addressAndTokenValidation() throws {
        for address in ["", "host:80", "https://user@mac.local", "https://mac.local/path",
                        "https://mac.local#secret", "file:///etc", "http://mac.local:70000"] {
            #expect(throws: DecodeError.self) {
                try ServerConfiguration(address: address, token: "", includeContext: false)
            }
        }
        #expect(throws: DecodeError.self) {
            try ServerConfiguration(address: "http://localhost", token: "a\nb", includeContext: true)
        }
        let config = try ServerConfiguration(address: " http://100.64.0.8:8765 ", token: " key ", includeContext: false)
        #expect(config.url.host == "100.64.0.8")
        #expect(config.token == "key")
    }

    // The integration script launches an isolated, authenticated mock with throwaway storage.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIPSYNC_TEST_URL"] != nil && ProcessInfo.processInfo.environment["LIPSYNC_SAMPLE_GIF"] == nil))
    func swiftToFastAPI() async throws {
        let address = try #require(ProcessInfo.processInfo.environment["LIPSYNC_TEST_URL"])
        let server = try ServerConfiguration(address: address, token: "integration", includeContext: true)
        let decoder = ServerDecoder(configuration: { server })
        let health = try await decoder.checkConnection()
        #expect(health.mock)
        let frames = Array(repeating: frame, count: 25)
        let video = MouthClip(frames: frames)
        let result = try await decoder.decode(video, context: "What time? 👋")
        #expect(result.mock)
        #expect(result.text.hasPrefix("[Demo]"))
        #expect(result.alternatives.count == 2)
        let av = MouthClip(frames: frames, audio: Data(count: 32_000))
        let whispered = try await decoder.decode(av, context: "")
        #expect(whispered.text == result.text)
        try await decoder.calibrate(video, index: 0, phrase: "Let’s meet up soon.")
        let initial: CalibrationStatus = try await decoder.trainingRequest("v1/calibration")
        #expect(initial.prompts.count == 24)
        #expect(initial.nextIndex == 0)
        try await decoder.calibrate(video, index: 1, phrase: initial.prompts[1])
        let updated = try await decoder.calibrationStatus(matching: initial.prompts)
        #expect(updated.saved == [1])
        #expect(updated.nextIndex == 0)
        do {
            try await decoder.trainOnMac()
            Issue.record("Demo server accepted a training request")
        } catch DecodeError.unauthorized {}
        let wrongToken = ServerDecoder(configuration: {
            try ServerConfiguration(address: address, token: "wrong", includeContext: false)
        })
        do {
            _ = try await wrongToken.checkConnection()
            Issue.record("Server accepted the wrong token")
        } catch DecodeError.unauthorized {}
    }
}

#if os(macOS)
@Test(.enabled(if: ProcessInfo.processInfo.environment["LIPSYNC_SAMPLE_GIF"] != nil))
func pretrainedVideoOverHTTP() async throws {
    let environment = ProcessInfo.processInfo.environment
    let path = try #require(environment["LIPSYNC_SAMPLE_GIF"])
    let address = try #require(environment["LIPSYNC_TEST_URL"])
    let config = try ServerConfiguration(address: address, token: "integration", includeContext: false)
    let server = ServerDecoder(configuration: { config })
    let clip = try MouthClip.sample(at: URL(fileURLWithPath: path))
    let output = try await server.decode(clip, context: "")
    #expect(!output.mock)
    #expect(!output.text.isEmpty)
    #expect(output.alternatives.count == 2)
    // This test runs only against the temporary server and its empty data directory.
    let corrected = output.text + " today"
    let receipt = try await server.correct(clip, phrase: corrected, original: output.text)
    #expect(receipt == .saved)
    let next = try await server.decode(clip, context: "")
    #expect(next.text == corrected)
    #expect(next.original == output.text)
    #expect(next.alternatives.contains(output.text))
}
#endif
