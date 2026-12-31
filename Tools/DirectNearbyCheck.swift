// xcrun swiftc -swift-version 6 -D LIPSYNC_LOOPBACK_TEST Shared/*.swift Mac/{NearbyReceiver,USBReceiver}.swift Tools/DirectNearbyCheck.swift -o .build/direct-check
// Run .build/direct-check on macOS 15+. Add --expiry to exercise the 25 s deadline.
#if LIPSYNC_LOOPBACK_TEST
import Foundation
import Network
import Synchronization

@main enum DirectNearbyCheck {
    static func main() throws {
        let queue = DispatchQueue(label: "LipSync.direct-test")
        let states = Mutex<[USBState]>([])
        let packets = DispatchSemaphore(value: 0)
        let errors = DispatchSemaphore(value: 0)
        let port = UInt16.random(in: 49152...65535)
        func receiver(_ host: String) -> NearbyReceiver {
            NearbyReceiver(direct: (host, port), onState: { state in
                states.withLock { $0.append(state) }
                if case .error = state { errors.signal() }
            }, onReading: { payload in
                precondition(payload == ReadingWire.pairingRequestPayload)
                packets.signal()
            })
        }
        let invalid = receiver("example.com")
        invalid.start()
        precondition(errors.wait(timeout: .now() + 1) == .success)
        invalid.stop()
        let mac = receiver("127.0.0.1")
        mac.start()
        Thread.sleep(forTimeInterval: 1.2)
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .init(rawValue: port)!)
        let listener = try NWListener(using: params)
        let peers = Mutex<[NWConnection]>([])
        listener.newConnectionHandler = { peer in
            let count = peers.withLock { $0.append(peer); return $0.count }
            peer.start(queue: queue)
            let data = count == 1 ? Data("LSF1test".utf8) : ReadingWire.pairingRequest()
            peer.send(content: data, completion: .idempotent)
        }
        listener.start(queue: queue)
        precondition(packets.wait(timeout: .now() + 8) == .success)
        precondition(peers.withLock { $0.count } == 2)
        mac.resetConnection()
        precondition(packets.wait(timeout: .now() + 5) == .success)
        precondition(peers.withLock { $0.count } == 3)
        precondition(states.withLock { $0.filter { $0 == .connected }.count } == 2)
        print("Late launch, hostname rejection, plaintext rejection and direct reconnect passed")
        listener.cancel()
        peers.withLock { $0.forEach { $0.forceCancel() } }
        if CommandLine.arguments.contains("--expiry") {
            let began = Date()
            precondition(errors.wait(timeout: .now() + 30) == .success)
            precondition(Date().timeIntervalSince(began) >= 24)
            print("Direct retry deadline passed")
        }
        mac.stop()
    }
}
#endif
