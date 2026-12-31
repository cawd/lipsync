import Foundation
import Testing
@testable import Timeline

struct FrameTimelineTests {
    @Test func thirtyFPSPicksTheSameFramesAcrossClockOrigins() throws {
        func sampled(_ origin: Double) throws -> [Data] {
            var timeline = FrameTimeline()
            for i in 0..<360 {
                timeline.append(at: origin + Double(i) / 30) { Data([UInt8(truncatingIfNeeded: i)]) }
            }
            return try timeline.finish()
        }
        let zero = try sampled(0)
        #expect(zero.count == 300)
        #expect(try sampled(10_000) == zero)
        #expect(try sampled(170_400.321) == zero)
    }

    private func makeTimeline(count: Int) -> FrameTimeline {
        var timeline = FrameTimeline()
        for i in 0..<count {
            timeline.append(at: 10 + Double(i) / 25) { Data([UInt8(truncatingIfNeeded: i)]) }
        }
        return timeline
    }

    @Test func skipsDuplicateSlotsBeforeVisionAndCapsAtFifteenSeconds() throws {
        var timeline = FrameTimeline()
        var crops = 0
        for i in 0..<480 {
            timeline.append(at: Double(i) / 30) {
                crops += 1
                return Data([1])
            }
        }
        #expect(crops == 375)
        #expect(try timeline.finish().count == 375)
    }

    @Test func fillsBriefGapsAtBothEndsAndInMiddle() throws {
        var timeline = FrameTimeline()
        for i in [0, 1, 2, 4, 5, 6, 7] {
            timeline.append(at: Double(i) / 25) { i == 0 || i == 7 ? nil : Data([UInt8(i)]) }
        }
        #expect(try timeline.finish().map { $0[0] } == [1, 1, 2, 2, 4, 5, 6, 6])
        #expect(try timeline.finish(padTrailingMisses: false).map { $0[0] } == [1, 1, 2, 2, 4, 5, 6])
        // Reading the shorter silent hold must leave the audio-aligned end intact.
        #expect(try timeline.finish().count == 8)
        #expect(try timeline.alignAudio(Data(count: 8 * 640 * 2), startingAt: 0).count == 8 * 640 * 2)
    }

    @Test func rejectsShortClipsAndLongTrackingGaps() {
        #expect(throws: FrameTimeline.Problem.tooShort) { try makeTimeline(count: 4).finish() }
        var timeline = makeTimeline(count: 20)
        timeline.append(at: 11.2) { Data([5]) }
        #expect(throws: FrameTimeline.Problem.trackingLost) { try timeline.finish() }
        #expect(throws: FrameTimeline.Problem.trackingLost) { try timeline.finish(padTrailingMisses: false) }
    }

    @Test func alignsEarlyAndLateWhispersToTheFirstCameraFrame() throws {
        let timeline = makeTimeline(count: 25)
        let pcm = Data(repeating: 90, count: 32_000)
        let late = try timeline.alignAudio(pcm, startingAt: 10.01)
        #expect(late.count == 32_000)
        #expect(late.prefix(320) == Data(count: 320))
        #expect(late[320] == 90)
        let early = try timeline.alignAudio(pcm, startingAt: 9.99)
        #expect(early.count == 32_000)
        #expect(early[31_679] == 90)
        #expect(early.suffix(320) == Data(count: 320))
        #expect(throws: FrameTimeline.Problem.audioMissing) { try timeline.alignAudio(pcm, startingAt: nil) }
        #expect(throws: FrameTimeline.Problem.audioMissing) { try timeline.alignAudio(pcm, startingAt: 10.5) }
        #expect(throws: FrameTimeline.Problem.audioMissing) { try timeline.alignAudio(Data(), startingAt: 10) }
    }
}
