import Foundation
import Network

/// A connection to macOS's usbmuxd service (/var/run/usbmuxd), the daemon
/// Finder and Xcode use to reach iPhones and iPads over USB.
///
/// Messages to usbmuxd are framed plists. After a successful "Connect", the
/// same socket becomes a raw pipe to a port on the device; the iPad app then
/// talks one JSON object per line.
@MainActor
final class MuxSocket {
    private let conn: NWConnection
    private var buffer = Data()
    private(set) var isClosed = false
    private var readyContinuation: CheckedContinuation<Bool, Never>?
    private var dataContinuation: CheckedContinuation<Void, Never>?
    private var waitID = 0

    init(path: String) {
        conn = NWConnection(to: .unix(path: path), using: .tcp)
    }

    /// Opens the socket. Returns false if usbmuxd can't be reached.
    func open() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            readyContinuation = cont
            conn.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.stateChanged(state) }
            }
            conn.start(queue: .main)
        }
    }

    func send(_ data: Data) {
        guard !isClosed else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    /// Closes after anything already sent has been delivered (so a final
    /// error message reaches the iPad before we hang up).
    func close() {
        guard !isClosed else { return }
        markClosed()
        let conn = self.conn
        conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                  completion: .contentProcessed { _ in conn.cancel() })
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { conn.cancel() }   // don't wait forever
    }

    // MARK: Reading

    /// Next usbmuxd message body (a plist), or nil if closed / timed out.
    func readFrame(timeout: Double? = nil) async -> Data? {
        let deadline = timeout.map { ContinuousClock.now + .seconds($0) }
        while true {
            if buffer.count >= 16 {
                let length = Int(uint32LE(at: 0))
                guard length >= 16, length <= 1 << 20 else { close(); return nil }
                if buffer.count >= length {
                    let start = buffer.startIndex
                    let body = Data(buffer[(start + 16)..<(start + length)])
                    buffer = Data(buffer[(start + length)...])
                    return body
                }
            }
            if isClosed { return nil }
            if let deadline, ContinuousClock.now >= deadline { return nil }
            await waitForData(until: deadline)
        }
    }

    /// Next line from the iPad app (without the newline), or nil if closed / timed out.
    func readLine(timeout: Double? = nil) async -> Data? {
        let deadline = timeout.map { ContinuousClock.now + .seconds($0) }
        while true {
            if let i = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<i])
                buffer = Data(buffer[buffer.index(after: i)...])
                return line
            }
            if buffer.count > 16_384 { close(); return nil }
            if isClosed { return nil }
            if let deadline, ContinuousClock.now >= deadline { return nil }
            await waitForData(until: deadline)
        }
    }

    // MARK: Internals

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            readyContinuation?.resume(returning: true)
            readyContinuation = nil
            receive()
        case .waiting:
            conn.cancel()          // e.g. socket missing: don't wait around
        case .failed, .cancelled:
            readyContinuation?.resume(returning: false)
            readyContinuation = nil
            markClosed()
        default:
            break
        }
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.wake()
                }
                if done || error != nil || self.buffer.count > 1 << 20 {
                    self.close()
                    return
                }
                self.receive()
            }
        }
    }

    private func markClosed() {
        isClosed = true
        wake()
    }

    private func wake() {
        let cont = dataContinuation
        dataContinuation = nil
        cont?.resume()
    }

    private func waitForData(until deadline: ContinuousClock.Instant?) async {
        waitID += 1
        let id = waitID
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            dataContinuation = cont
            if let deadline {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    guard let self, self.waitID == id else { return }
                    self.wake()
                }
            }
        }
    }

    private func uint32LE(at offset: Int) -> UInt32 {
        let s = buffer.startIndex + offset
        return UInt32(buffer[s]) | UInt32(buffer[s + 1]) << 8
            | UInt32(buffer[s + 2]) << 16 | UInt32(buffer[s + 3]) << 24
    }
}

/// The few usbmuxd requests we need.
@MainActor
enum Usbmux {
    static let socketPath = "/var/run/usbmuxd"
    private static var tag: UInt32 = 0

    enum Event {
        case attached(id: Int, udid: String, usb: Bool)
        case detached(id: Int)
        case other
    }

    enum ConnectResult {
        case connected(MuxSocket)
        case refused        // nothing listening on that port (app not open)
        case failed
    }

    /// Starts listening for devices being plugged in / unplugged.
    static func listen() async -> MuxSocket? {
        let socket = MuxSocket(path: socketPath)
        guard await socket.open() else { return nil }
        socket.send(frame(["MessageType": "Listen"]))
        guard let body = await socket.readFrame(timeout: 5),
              let reply = plist(body), (reply["Number"] as? Int) == 0 else {
            socket.close()
            return nil
        }
        return socket
    }

    static func nextEvent(_ socket: MuxSocket) async -> Event? {
        guard let body = await socket.readFrame(), let msg = plist(body) else { return nil }
        switch msg["MessageType"] as? String {
        case "Attached":
            guard let id = msg["DeviceID"] as? Int else { return .other }
            let props = msg["Properties"] as? [String: Any] ?? [:]
            let udid = props["SerialNumber"] as? String ?? String(id)
            let usb = (props["ConnectionType"] as? String ?? "USB") == "USB"
            return .attached(id: id, udid: udid, usb: usb)
        case "Detached":
            guard let id = msg["DeviceID"] as? Int else { return .other }
            return .detached(id: id)
        default:
            return .other
        }
    }

    /// Opens a pipe to `port` on the device.
    static func connect(device: Int, port: UInt16) async -> ConnectResult {
        let socket = MuxSocket(path: socketPath)
        guard await socket.open() else { return .failed }
        socket.send(frame(["MessageType": "Connect", "DeviceID": device,
                           "PortNumber": Int(port.bigEndian)]))   // usbmuxd wants network byte order
        guard let body = await socket.readFrame(timeout: 5), let reply = plist(body) else {
            socket.close()
            return .failed
        }
        switch reply["Number"] as? Int {
        case 0: return .connected(socket)
        case 3: socket.close(); return .refused
        default: socket.close(); return .failed
        }
    }

    private static func frame(_ message: [String: Any]) -> Data {
        var dict = message
        dict["ClientVersionString"] = "pencil-trackpad"
        dict["ProgName"] = "pencil-trackpad"
        dict["kLibUSBMuxVersion"] = 3
        let body = (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
        tag &+= 1
        var data = Data()
        for value in [UInt32(16 + body.count), 1, 8, tag] {   // length, version, type (plist), tag
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(body)
        return data
    }

    private static func plist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
