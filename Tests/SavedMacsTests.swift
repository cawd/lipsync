import Foundation
import Testing
@testable import LipSyncCore

@Test func offerCarriesOptionalMacName() throws {
    var offer = ProtocolOffer(appVersion: "1")
    let plain = try JSONEncoder().encode(offer)
    #expect(!String(decoding: plain, as: UTF8.self).contains("macName"))
    #expect(try JSONDecoder().decode(ProtocolOffer.self, from: plain).macName == nil)
    offer.macName = "Studio"
    let decoded = try JSONDecoder().decode(ProtocolOffer.self, from: JSONEncoder().encode(offer))
    guard case .agreed(let agreement) = ProtocolOutcome.negotiate(mac: decoded, phone: .current, seenBy: .phone) else {
        Issue.record("No agreement"); return
    }
    #expect(agreement.macName == "Studio")
}

@Test func renamingTouchesOnlyThatMac() throws {
    let list = SavedMacs(storage: SavedMacsMemory(), earlier: nil)
    let a = Data(repeating: 1, count: 32), b = Data(repeating: 2, count: 32)
    try list.save(a)
    try list.save(b, name: "Desk")
    try list.rename(a, to: "Studio")
    #expect(try list.all().map(\.name) == ["Studio", "Desk"])
    #expect(try list.load() == b)
}
