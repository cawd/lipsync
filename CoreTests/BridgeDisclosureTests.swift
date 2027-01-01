import Testing
@testable import LipSyncPhoneCore

@Test func disclosureLinesAreBalanced() {
    let lines = BridgeDisclosure.lines(replaces: false)
    #expect(lines.count == 2)
    #expect(abs(lines[0].count - lines[1].count) <= 4)
    #expect(BridgeDisclosure.spoken(replaces: false) == "Share face motion and images while reading or previewing.")
    #expect(BridgeDisclosure.text(replaces: true).hasSuffix("\nReplaces your old Mac."))
}
