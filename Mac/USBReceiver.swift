import Darwin
import Foundation
import Synchronization

enum USBState: Equatable, Sendable {
    case disconnected, waitingForApp, waitingForConnect, connected, error(String)
}

/// One serial reader per Mac app. All callbacks run on the reader queue.
final class USBReceiver: Sendable {
    private let queue = DispatchQueue(label: "LipSync.USB", qos: .userInitiated)
    private let current = Mutex<USBSession?>(nil)
    private let socketPath: String
    private let onFrame: @Sendable (FaceFrame) -> Void
    private let onState: @Sendable (USBState) -> Void
    private let onReading: @Sendable (Data) -> Void

    init(socketPath: String,
         onFrame: @escaping @Sendable (FaceFrame) -> Void,
         onState: @escaping @Sendable (USBState) -> Void,
         onReading: @escaping @Sendable (Data) -> Void = { _ in }) {
        self.socketPath = socketPath
        self.onFrame = onFrame
        self.onState = onState
        self.onReading = onReading
    }

    func start() {
        current.withLock { session in
            guard session == nil else { return }
            let reader = USBSession(path: socketPath)
            session = reader
            queue.async { [onFrame, onState, onReading] in
                reader.run(onFrame: onFrame, onState: onState, onReading: onReading)
            }
        }
    }

    /// Only small control packets travel from the Mac to the phone.
    func sendControl(_ packet: Data) -> Bool {
        current.withLock { $0?.sendControl(packet) == true }
    }

    /// A new connection always starts in mesh-only mode with no shared keys.
    func resetConnection() {
        current.withLock { $0?.resetConnection() }
    }

    func stop() {
        current.withLock { session in
            session?.cancel()
            session = nil
        }
    }

    deinit { stop() }
}

private final class USBSession: Sendable {
    private let path: String
    private let io = Mutex((cancelled: false, fd: Int32(-1), streaming: false))
    private let wake = DispatchSemaphore(value: 0)
    private var cancelled: Bool { io.withLock { $0.cancelled } }

    init(path: String) { self.path = path }

    func cancel() {
        io.withLock {
            $0.cancelled = true
            // The reader owns close(). Wake a pending read without racing fd reuse.
            if $0.fd >= 0 { shutdown($0.fd, SHUT_RDWR) }
        }
        wake.signal()
    }

    func resetConnection() {
        io.withLock {
            guard $0.streaming else { return }
            $0.streaming = false
            shutdown($0.fd, SHUT_RDWR)
        }
    }

    func sendControl(_ packet: Data) -> Bool {
        io.withLock { state in
            guard !state.cancelled, state.streaming, !packet.isEmpty else { return false }
            // The socket is nonblocking. Keep the fd locked against close/reuse,
            // and drop the connection on a short write rather than split a command.
            var n: Int
            repeat {
                n = packet.withUnsafeBytes { send(state.fd, $0.baseAddress, $0.count, 0) }
            } while n < 0 && errno == EINTR
            guard n != packet.count else { return true }
            state.streaming = false
            shutdown(state.fd, SHUT_RDWR)
            return false
        }
    }

    func run(onFrame: (FaceFrame) -> Void, onState: (USBState) -> Void, onReading: (Data) -> Void) {
        var last: USBState?
        func report(_ state: USBState) {
            guard !cancelled, state != last else { return }
            last = state
            onState(state)
        }

        while !cancelled {
            do {
                let usb = try withSocket { try $0.usbDevices() }
                report(usb.isEmpty ? .disconnected : .waitingForApp)
                for id in usb where !cancelled {
                    do {
                        try withSocket { socket in
                            guard try socket.connectToPhone(id) else { return }
                            io.withLock { $0.streaming = true }
                            // A single phone can wait for the user to tap Connect.
                            // Keep probing when several devices are attached.
                            if usb.count == 1 { report(.waitingForConnect) }
                            var idleTimeout: Int? = usb.count == 1 ? nil : 3
                            var topology = [UInt16]()
                            while !cancelled {
                                try autoreleasepool {
                                    let header = try socket.read(FaceWire.headerSize, idleTimeout: idleTimeout)
                                    // Keep keys through a brief camera stall. Stale
                                    // tracking still stops holds after 250 ms.
                                    if ReadingWire.isReading(header) {
                                        let length = try ReadingWire.payloadSize(header)
                                        let payload = try socket.read(length)
                                        // An offer alone doesn't start tracking. Leave an
                                        // unrecognized phone waiting for an explicit tap.
                                        if payload == ReadingWire.pairingRequestPayload ||
                                            ReadingWire.isResumeApproval(payload) {
                                            report(.connected)
                                            idleTimeout = payload == ReadingWire.pairingRequestPayload ? 100 : 15
                                        }
                                        if !cancelled { onReading(payload) }
                                        return
                                    }
                                    idleTimeout = 15
                                    let length = try FaceWire.payloadSize(header)
                                    let frame = try FaceWire.decode(socket.read(length), topology: &topology)
                                    report(.connected)
                                    if !cancelled { onFrame(frame) }
                                }
                            }
                        }
                    } catch MuxError.closed {
                        report(.waitingForApp)
                    } catch {
                        report(.error("Couldn’t read the stream. Check both apps are up to date."))
                    }
                }
            } catch {
                report(.error("Can’t reach the Mac’s USB service. Reconnect your iPhone."))
            }
            _ = wake.wait(timeout: .now() + 1)
        }
    }

    private func withSocket<T>(_ body: (MuxSocket) throws -> T) throws -> T {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuxError.closed }
        defer {
            io.withLock { $0.fd = -1; $0.streaming = false }
            close(fd)
        }
        try io.withLock {
            guard !$0.cancelled else { throw MuxError.closed }
            $0.fd = fd
        }
        let socket = MuxSocket(fd: fd)
        try socket.open(path)
        return try autoreleasepool { try body(socket) }
    }
}

private enum MuxError: Error { case closed, invalid }

/// macOS usbmuxd uses a little-endian 16-byte plist envelope and a network-order TCP port.
private struct MuxSocket {
    let fd: Int32

    func open(_ path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout.size(ofValue: address)
        address.sun_len = UInt8(size)
        let bytes = path.utf8
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw MuxError.invalid }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        var yes: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw MuxError.closed }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(size)) }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { throw MuxError.closed }
            try wait(POLLOUT, until: .now() + 3)
        }
    }

    private func wait(_ events: Int32, until deadline: DispatchTime?) throws {
        var socket = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            var ms: Int32 = -1
            if let deadline {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline.uptimeNanoseconds else { throw MuxError.closed }
                ms = Int32((deadline.uptimeNanoseconds - now + 999_999) / 1_000_000)
            }
            let ready = poll(&socket, 1, ms)
            if ready > 0 { return }
            guard ready < 0, errno == EINTR else { throw MuxError.closed }
        }
    }

    func read(_ count: Int, idleTimeout: Int? = 3) throws -> Data {
        var deadline = idleTimeout.map { DispatchTime.now() + .seconds($0) }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                try wait(POLLIN, until: deadline)
                let n = recv(fd, bytes.baseAddress! + offset, count - offset, 0)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw MuxError.closed }
                // Only silence between records is tolerated. A partial
                // header must finish promptly, just like any payload.
                if offset == 0 && n < count && idleTimeout != 3 { deadline = .now() + 3 }
                offset += n
            }
        }
        return data
    }

    func usbDevices() throws -> [Int] {
        let reply = try request(["MessageType": "ListDevices"])
        guard let devices = reply["DeviceList"] as? [[String: Any]] else { throw MuxError.invalid }
        return devices.compactMap { device in
            guard let props = device["Properties"] as? [String: Any],
                  props["ConnectionType"] as? String == "USB" else { return nil }
            return (device["DeviceID"] ?? props["DeviceID"]) as? Int
        }
    }

    /// On success the same socket carries the iPhone's byte stream.
    func connectToPhone(_ id: Int) throws -> Bool {
        let result = try request(["MessageType": "Connect", "DeviceID": id,
                                  "PortNumber": Int(FaceWire.port.bigEndian)])
        guard let code = result["Number"] as? Int else { throw MuxError.invalid }
        return code == 0
    }

    private func request(_ fields: [String: Any]) throws -> [String: Any] {
        var message = fields
        message["ClientVersionString"] = "LipSync/1.0"
        message["ProgName"] = "LipSync"
        message["kLibUSBMuxVersion"] = 3
        let plist = try PropertyListSerialization.data(fromPropertyList: message, format: .xml, options: 0)
        let header: [UInt32] = [UInt32(16 + plist.count), 1, 8, 1]
        var request = header.withUnsafeBytes { Data($0) }
        request.append(plist)
        let written = request.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard written == request.count else { throw MuxError.closed }

        let response = try read(16)
        let size = response.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        guard (17...1_048_576).contains(size), response.dropFirst(4) == request[4..<16],
              let result = try PropertyListSerialization.propertyList(
                from: read(size - 16), format: nil) as? [String: Any] else { throw MuxError.invalid }
        return result
    }
}
