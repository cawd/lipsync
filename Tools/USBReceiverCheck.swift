// xcrun swiftc -swift-version 6 Shared/*.swift Mac/{USBReceiver,NearbyReceiver,Viewer,ReadingSession,WindowJoiner,ReaderProcess,SelfImprovement}.swift Tools/USBReceiverCheck.swift -o .build/usb-check
// A synthetic usbmuxd socket. No phone, camera, reader or actual USB service.
import Darwin
import Foundation
import simd

@main enum USBReceiverCheck {
    static func socketReady(_ fd: Int32) {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        precondition(poll(&p, 1, 4_000) == 1, "Timed out waiting for USB client")
    }

    static func respond(_ server: Int32, _ kind: String, _ fields: [String: Any]) throws -> FileHandle {
        socketReady(server)
        let peer = FileHandle(fileDescriptor: accept(server, nil, nil), closeOnDealloc: true)
        socketReady(peer.fileDescriptor)
        let header = peer.readData(ofLength: 16)
        precondition(header.count == 16)
        let length = header.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        let request = try PropertyListSerialization.propertyList(
            from: peer.readData(ofLength: length - 16), format: nil) as! [String: Any]
        precondition(request["MessageType"] as? String == kind)
        let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        let prefix = withUnsafeBytes(of: UInt32(data.count + 16)) { Data($0) }
        try peer.write(contentsOf: prefix + header.dropFirst(4) + data)
        return peer
    }

    static func connect(_ server: Int32) throws -> FileHandle {
        let device: [String: Any] = ["DeviceID": 1, "Properties": ["ConnectionType": "USB"]]
        try respond(server, "ListDevices", ["DeviceList": [device]]).close()
        return try respond(server, "Connect", ["Number": 0])
    }

    @MainActor static func main() async throws {
        let path = "/private/tmp/lipsync-\(UUID().uuidString)"
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        precondition(server >= 0)
        defer { close(server) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout.size(ofValue: addr)
        addr.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(size)) }
        }
        precondition(bound == 0 && listen(server, 2) == 0)
        defer { unlink(path) }

        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition() {
                precondition(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let viewer = Viewer(reading: ReadingSession(), socketPath: path)
        viewer.launch(offerClip: true)
        precondition(viewer.showingSetup && viewer.searching && !viewer.setupNearby && !viewer.nearby)
        defer { viewer.stop() }
        let idle = try connect(server)
        try await wait { viewer.link == .waitingForConnect }
        viewer.cancelSetup(dismiss: true)
        precondition(!viewer.searching && !viewer.showingSetup && viewer.link == .disconnected)
        try idle.close()
        viewer.presentSetup()
        precondition(viewer.searching && !viewer.nearby)
        print("QR-first USB setup, Skip and reopening passed.")
        let peer = try connect(server)
        try await wait { viewer.link == .waitingForConnect }
        precondition(!viewer.tracked && viewer.reading.phase == .off && viewer.reading.generation == nil)
        let frame = FaceFrame(timestamp: 1, isTracked: true, pose: matrix_identity_float4x4,
                              shapes: ["fitGeneration": 1], vertices: [.zero, .zero, .zero], indices: [0,1,2])
        try peer.write(contentsOf: FaceWire.encode(frame, includeTopology: true))
        try await wait { viewer.tracked && viewer.link == .connected }
        try await wait { !viewer.tracked }
        precondition(viewer.link == .connected && viewer.reading.generation == nil)
        // Longer than the old three-second inter-packet timeout. Topology
        // reuse also checks that we haven't silently replaced the connection.
        try await Task.sleep(for: .seconds(3))
        precondition(viewer.link == .connected)
        try peer.write(contentsOf: FaceWire.encode(frame, includeTopology: false))
        try await wait { viewer.tracked }
        try peer.close()
        try await wait { viewer.link == .waitingForApp && !viewer.tracked }
        let replacement = try connect(server)
        try await wait { viewer.link == .waitingForConnect }
        try replacement.write(contentsOf: FaceWire.encode(frame, includeTopology: true))
        try await wait { viewer.tracked && viewer.link == .connected }
        precondition(viewer.reading.phase == .off)
        viewer.stop()
        precondition(viewer.link == .disconnected && !viewer.tracked)
        socketReady(replacement.fileDescriptor)
        precondition(replacement.readData(ofLength: 1).isEmpty)
        print("Passive app detection, stale tracking, stream pause, USB reconnect and app shutdown passed.")
    }
}
