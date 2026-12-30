import Foundation
import Testing
@testable import Timeline

@Test func tracksLocalInnerMouthChangesWithoutExposurePulses() {
    var signal = MouthActivity()
    signal.update(Data(repeating: 40, count: 88*88))
    var pixels = Data(repeating: 90, count: 88*88)
    signal.update(pixels)
    #expect(signal.levels == [0, 0, 0])
    for row in 40..<46 {
        for column in 41..<47 { pixels[row * 88 + column] = 200 }
    }
    signal.update(pixels)
    #expect(signal.levels == [0, 1, 0])
    signal.update(pixels)
    #expect(signal.levels[1] < 1)
    signal.update(Data())
    #expect(signal.levels == [0, 0, 0])
}

@Test func rejectsOnlyNearFrozenHolds() {
    let first = Data(repeating: 65, count: 88*88)
    let fixed = Array(repeating: first, count: 5)
    #expect(FrozenMouth.detected(fixed))
    // Sensor noise within each block, and automatic exposure changes.
    let noisy = Data((0..<(88*88)).map { UInt8(96 + ($0 % 4)) })
    #expect(FrozenMouth.detected([first, noisy, first, noisy, noisy]))
    var moving = first
    for row in 36..<44 {
        for column in 36..<44 { moving[row * 88 + column] += 3 }
    }
    #expect(!FrozenMouth.detected([first, moving, first, first, first]))
    #expect(!FrozenMouth.detected(Array(repeating: first, count: 374) + [moving]))
    #expect(!FrozenMouth.detected([moving] + fixed))
    #expect(!FrozenMouth.detected([first, first, first, first]))
    #expect(!FrozenMouth.detected(fixed + [Data()]))
}

private func mouthLine(shift: Int = 0, gain: Int = 1, opening: Int = 0) -> Data {
    var pixels = Data(repeating: 0, count: 88 * 88)
    for row in 0..<88 {
        for column in 0..<88 {
            let x = Double(column - 44 - shift) / 18
            let y = Double(row - 44) / 5
            let line = Int((95 - 60 * exp(-x*x - y*y)).rounded())
            let change = (38..<50).contains(row) && (32..<56).contains(column) ? opening : 0
            pixels[row * 88 + column] = UInt8(line * gain + 7 + change)
        }
    }
    return pixels
}

@Test func quietHoldAccountsForExposureAndSmallRigidShifts() {
    let first = mouthLine()
    let shifted = mouthLine(shift: 2, gain: 2)
    let frames = (0..<25).map { $0.isMultiple(of: 2) ? first : shifted }
    #expect(!FrozenMouth.detected(frames))
    #expect(QuietHold.detected(frames))
}

@Test func quietHoldRequiresConsistentContrastAndOneFullSecond() {
    // Two halves exactly eight luma levels apart give a standard deviation of four.
    var split = Data(repeating: 64, count: 88 * 88)
    for y in 0..<88 {
        for x in 0..<44 { split[y * 88 + x] = 72 }
    }
    let frames = Array(repeating: split, count: 25)
    #expect(QuietHold.detected(frames))
    #expect(!QuietHold.detected(Array(frames.dropFirst())))
    #expect(!QuietHold.detected(Array(repeating: split, count: 376)))
    #expect(!QuietHold.detected(frames + [Data()]))
    split[30 * 88 + 30] -= 1
    #expect(!QuietHold.detected(frames + [split]))
    #expect(!QuietHold.detected(Array(repeating: Data(repeating: 80, count: 88 * 88), count: 25)))
}

@Test func quietHoldProtectsSinglePoseEvenAtLongHoldBoundaries() {
    let first = mouthLine()
    let changed = mouthLine(opening: 20)
    let fixed = Array(repeating: first, count: 375)
    #expect(QuietHold.detected(fixed))
    for index in [0, 187, 374] {
        var frames = fixed
        frames[index] = changed
        #expect(!QuietHold.detected(frames))
    }
}

@Test func quietHoldProtectsPeriodicAndGradualChanges() {
    let poses = (0...4).map { mouthLine(opening: 4 * $0) }
    let periodic = (0..<25).map { $0.isMultiple(of: 4) ? poses[4] : poses[0] }
    #expect(!QuietHold.detected(periodic))
    // Each adjacent change is quiet on its own. Four steps together are distinct.
    for step in 1...4 {
        let pair = Array(repeating: poses[step - 1], count: 24) + [poses[step]]
        #expect(QuietHold.detected(pair))
    }
    #expect(!QuietHold.detected(poses + Array(repeating: poses[4], count: 20)))
}

@Test func quietHoldMatchesReferenceOnBothSidesOfResidualLimit() {
    // Same synthetic fixture as quiet_motion_test.py. Changing just one
    // pixel by one luma level takes the peak from 0.179985 to 0.180043.
    let prefix = Array(repeating: mouthLine(), count: 24)
    var last = mouthLine(opening: 11)
    for i in 0..<52 { last[(38 + i / 24) * 88 + 32 + i % 24] += 1 }
    #expect(QuietHold.detected(prefix + [last]))
    last[40 * 88 + 36] += 1
    #expect(!QuietHold.detected(prefix + [last]))
}
