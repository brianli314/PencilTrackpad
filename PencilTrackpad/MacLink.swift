import Combine
import CryptoKit
import Foundation
import Network
import Security
import SwiftUI

/// The connection to agent.py on the Mac.
///
/// The app listens on 127.0.0.1:2345 only. The Mac's usbmuxd tunnels the USB
/// cable to that port, so the app is reachable over the cable and nothing on
/// Wi-Fi can connect. Messages are one JSON object per line, both directions.
@MainActor
final class MacLink: ObservableObject {
    struct Status {
        var text: String
        var color: Color
        var isReady: Bool
    }

    static let port: NWEndpoint.Port = 2345   // must match APP_PORT in agent.py

    static let waitingText = "Click Connect in Pencil Trackpad on your Mac"

    @Published private(set) var status = Status(text: MacLink.waitingText, color: .gray, isReady: false)
    @Published var hoverDetected = false
    @Published var dragLocked = false
    @Published private(set) var displayAspect: Double?   // width / height of the Mac's main display
    @Published private(set) var localPaused = false   // paused from the Pencil, on this iPad

    /// Called when a session ends, so the input view can drop any held button.
    var onReset: (() -> Void)?

    private var listener: NWListener?
    private var connection: NWConnection?
    private var buffer = Data()
    private var authed = false
    private var paused = false
    private var stopped = true
    private var lastError: String?
    private var awaitingPair = false     // only accept a key right after we asked to pair

    var isReady: Bool { authed }

    // MARK: Listener

    func start() {
        stopped = false
        guard listener == nil else { return }

        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true                       // send small messages immediately
        }
        // Loopback only: reachable through the USB tunnel, not over the network.
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: Self.port)
        params.allowLocalEndpointReuse = true

        do {
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.accept(conn) }
            }
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerChanged(state) }
            }
            l.start(queue: .main)
            listener = l
            if connection == nil && lastError == nil { setStatus(Self.waitingText, .gray) }
        } catch {
            setStatus("Couldn't listen on port \(Self.port): \(error.localizedDescription)", .red)
            retryLater()
        }
    }

    func stop() {
        stopped = true
        connection?.cancel()
        connection = nil
        listener?.cancel()
        listener = nil
        resetSession()
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let p = listener?.port, p != Self.port {
                setStatus("Listening on the wrong port (\(p.rawValue))", .red)
            }
        case .failed(let error):
            listener?.cancel()
            listener = nil
            setStatus("Listener failed: \(error.localizedDescription)", .red)
            retryLater()
        default:
            break
        }
    }

    private func retryLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            Task { @MainActor in
                guard let self, !self.stopped, self.listener == nil else { return }
                self.start()
            }
        }
    }

    // MARK: Connection

    private func accept(_ conn: NWConnection) {
        // Belt and braces: the listener is bound to loopback, but refuse any
        // peer that isn't loopback anyway.
        if case let .hostPort(host, _) = conn.endpoint, !Self.isLoopback(host) {
            conn.cancel()
            setStatus("Refused a connection that didn't come over USB", .red)
            return
        }
        if let old = connection {
            old.cancel()
            resetSession()
        }
        connection = conn
        buffer = Data()
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            Task { @MainActor in
                guard let self, let conn else { return }
                self.connectionChanged(conn, state)
            }
        }
        conn.start(queue: .main)
    }

    private func connectionChanged(_ conn: NWConnection, _ state: NWConnection.State) {
        guard conn === connection else { return }
        switch state {
        case .ready:
            // The Mac also connects briefly just to see that the app is open, so
            // stay quiet until it actually starts a session (sends a challenge).
            send(["t": "hello", "v": 1, "name": UIDevice.current.name])
            receive(on: conn)
        case .failed, .cancelled:
            connection = nil
            resetSession()
            if let lastError {
                setStatus(lastError, .red)
            } else {
                setStatus(Self.waitingText, .gray)
            }
        default:
            break
        }
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, conn === self.connection else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.drainLines()
                }
                if isComplete || error != nil || self.buffer.count > 16_384 {
                    conn.cancel()
                    return
                }
                self.receive(on: conn)
            }
        }
    }

    private func drainLines() {
        while let i = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<i])
            buffer = Data(buffer[buffer.index(after: i)...])
            handle(line)
        }
    }

    private func handle(_ line: Data) {
        guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = msg["t"] as? String else { return }

        switch type {
        case "challenge":
            guard let nonce = msg["nonce"] as? String else { return }
            lastError = nil
            if let key = KeyStore.load() {
                setStatus("Connecting…", .orange)
                send(["t": "auth", "mac": Self.hmacHex(key: key, message: nonce)])
            } else {
                awaitingPair = true
                send(["t": "pair"])
                setStatus("Approve pairing in the window on your Mac", .orange)
            }
        case "paired":
            // Ignore unless we asked: stops another local app from swapping in its own key.
            guard awaitingPair, KeyStore.load() == nil else { return }
            awaitingPair = false
            if let key = msg["key"] as? String, key.count >= 32 {
                KeyStore.save(key)
            }
        case "ok":
            authed = true
            paused = msg["paused"] as? Bool ?? false
            if let a = (msg["aspect"] as? NSNumber)?.doubleValue, a > 0.2, a < 5 { displayAspect = a }
            updateReadyStatus()
        case "status":
            paused = msg["paused"] as? Bool ?? false
            updateReadyStatus()
        case "error":
            let code = msg["code"] as? String ?? ""
            if code == "badkey" { KeyStore.delete() }
            lastError = code == "declined" ? "Pairing wasn't approved on the Mac"
                                           : (msg["msg"] as? String ?? "The Mac refused the connection")
            setStatus(lastError!, .red)
        default:
            break
        }
    }

    // MARK: Sending

    private func send(_ obj: [String: Any]) {
        guard let conn = connection,
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        conn.send(content: data + Data([0x0A]), completion: .contentProcessed { _ in })
    }

    /// Input events (move, click, scroll…). Dropped unless the Mac has accepted us.
    func sendInput(_ obj: [String: Any]) {
        guard authed, !localPaused || obj["t"] as? String == "up" else { return }
        send(obj)
    }

    // MARK: Helpers

    /// Called when the user taps the pad while not connected: clear any old error.
    func userTapped() {
        if lastError != nil && !authed {
            lastError = nil
            setStatus(Self.waitingText, .gray)
        }
    }

    func forgetKey() {
        KeyStore.delete()
        lastError = nil
        connection?.cancel()
    }

    func setLocalPaused(_ value: Bool) {
        localPaused = value
    }

    private func resetSession() {
        authed = false
        awaitingPair = false
        paused = false
        buffer = Data()
        onReset?()
    }

    private func updateReadyStatus() {
        if paused {
            setStatus("Paused on the Mac (press Enter in its terminal)", .orange, ready: true)
        } else {
            setStatus("Connected over USB", .green, ready: true)
        }
    }

    private func setStatus(_ text: String, _ color: Color, ready: Bool = false) {
        status = Status(text: text, color: color, isReady: ready)
    }

    private static func hmacHex(key: String, message: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8),
                                                  using: SymmetricKey(data: Data(key.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func isLoopback(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let a):
            return a.rawValue.first == 127
        case .ipv6(let a):
            if a == .loopback { return true }
            return a.asIPv4?.rawValue.first == 127
        case .name(let name, _):
            return name == "localhost"
        @unknown default:
            return false
        }
    }
}

/// The pairing key, kept in a private file inside the app's own storage, so
/// deleting the app deletes it along with everything else. The file is left
/// out of iCloud/Finder backups and is encrypted until the iPad is first
/// unlocked after a restart.
@MainActor
enum KeyStore {
    private static var url: URL? {
        guard let dir = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true) else { return nil }
        return dir.appendingPathComponent("pairing-key")
    }

    static func load() -> String? {
        migrateFromKeychain()
        guard let url, let data = try? Data(contentsOf: url),
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    static func save(_ key: String) {
        guard var url = Self.url else { return }
        do {
            try Data(key.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            print("Couldn't save pairing key:", error)
        }
    }

    static func delete() {
        if let url { try? FileManager.default.removeItem(at: url) }
        SecItemDelete(keychainQuery as CFDictionary)
    }

    // Earlier versions kept the key in the Keychain, which iPadOS can keep
    // after the app is deleted. Move it into the file once, then remove it.
    private static var migrated = false
    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "pencil-trackpad",
            kSecAttrAccount as String: "mac-key",
        ]
    }

    private static func migrateFromKeychain() {
        guard !migrated else { return }
        migrated = true
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, let old = String(data: data, encoding: .utf8) else { return }
        if let url, !FileManager.default.fileExists(atPath: url.path) {
            save(old)
        }
        SecItemDelete(keychainQuery as CFDictionary)
    }
}
