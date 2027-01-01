import Testing
@testable import LipSyncPhoneCore

@Test func bridgeContractVersion() {
    #expect(BridgeContract.apiVersion == 1)
}
