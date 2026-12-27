import AppKit
import Combine
import Foundation
import ServiceManagement

enum DeviceState: Equatable {
    case checking, noApp, ready, connecting, pairing, connected
}

struct DeviceInfo: Identifiable, Equatable {
    let id: Int            // usbmuxd's id while plugged in
    let udid: String       // stable device id
    var state: DeviceState = .checking
    var appName: String?
    var error: String?
    var short: String { String(udid.suffix(4)).uppercased() }
}

struct PairingRequest: Identifiable, Equatable {
    let id = UUID()
    let deviceID: Int
    let name: String
    let short: String
}

/// Finds iPads with Pencil Trackpad open, connects when asked, checks the
/// pairing key, and turns the iPad's messages into mouse events.
///
/// Security:
/// - Only the USB cable: the iPad app listens on 127.0.0.1, reached via usbmuxd.
/// - Pairing: the key is given to an iPad only after you approve it here; every
///   later connection must prove it has the key (HMAC challenge-response).
/// - 5 failed proofs within a minute block new connections for 5 minutes.
/// - Pointer input only.
@MainActor
final class Agent: ObservableObject {
    static let appPort: UInt16 = 2345   // must match MacLink.port in the iPad app

    @Published private(set) var devices: [DeviceInfo] = []
    @Published private(set) var pairingRequest: PairingRequest?
    @Published private(set) var paused = false
    @Published private(set) var usbOK = true
    @Published private(set) var axTrusted = false
    @Published private(set) var lastEvent: String?
    @Published private(set) var activeID: Int?
    @Published private(set) var names: [String: String]
    @Published private(set) var paired: [String]
    @Published private(set) var forgetPending = false   // a paired iPad wasn't connected to be told
    @Published private(set) var uninstalling = false
    @Published private(set) var uninstallError: String?
    @Published var autoConnect: Bool {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "autoConnect") }
    }

    var visibleDevices: [DeviceInfo] {
        devices.filter { [.ready, .connecting, .pairing, .connected].contains($0.state) }
    }
    var otherCount: Int { devices.count - visibleDevices.count }
    var activeName: String? { activeID.map { name($0) } }
    var isLocked: Bool { limiter.isBlocked }

    @MainActor
    private final class Runtime {
        var busy = false        // a tunnel to the app is open (probe or session)
        var cancel = false      // you clicked Disconnect/Cancel
        var noAuto = false      // ... so don't auto-reconnect until you click Connect
        var auto = false        // this session was started by auto-connect, not by you
        var socket: MuxSocket?
        var probe: Task<Void, Never>?
    }

    private let mouse = Mouse()
    private var key: String
    private var limiter = Limiter()
    private var runtimes: [Int: Runtime] = [:]
    private var pairContinuation: CheckedContinuation<Bool, Never>?

    init() {
        let defaults = UserDefaults.standard
        var storedKey = defaults.string(forKey: "pairKey") ?? ""
        if storedKey.count < 32 {
            storedKey = Pairing.newKey()
            defaults.set(storedKey, forKey: "pairKey")
        }
        key = storedKey
        names = defaults.dictionary(forKey: "names") as? [String: String] ?? [:]
        paired = defaults.stringArray(forKey: "paired") ?? []
        autoConnect = defaults.bool(forKey: "autoConnect")

        axTrusted = Accessibility.isTrusted
        if !axTrusted { Accessibility.prompt() }
        // Quitting mid-drag (or with drag lock on) must not leave the button held.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouse.release() }
        }
        Task { [weak self] in await self?.watchUSB() }
        Task { [weak self] in await self?.watchAccessibility() }
    }

    // MARK: Commands from the menu

    func connect(_ id: Int) {
        guard let rt = runtimes[id], let d = device(id), d.state == .ready else { return }
        rt.noAuto = false
        startSession(id, auto: false)
    }

    func userDisconnect(_ id: Int) {
        runtimes[id]?.noAuto = true
        disconnect(id)
    }

    func answerPair(_ ok: Bool) {
        let cont = pairContinuation
        pairContinuation = nil
        pairingRequest = nil
        cont?.resume(returning: ok)
    }

    func setPaused(_ value: Bool) {
        paused = value
        if value { mouse.release() }
        note(value ? "Input paused" : "Input resumed")
        if let id = activeID, let socket = runtimes[id]?.socket {
            send(socket, ["t": "status", "paused": value])
        }
    }

    func rename(_ id: Int, to newName: String) {
        guard let udid = device(id)?.udid else { return }
        let trimmed = String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if trimmed.isEmpty { names[udid] = nil } else { names[udid] = trimmed }
        UserDefaults.standard.set(names, forKey: "names")
    }

    /// Forgets the pairing on both sides. iPads that aren't connected erase
    /// their old key when they next try to connect and it's refused.
    func forgetAllPairings() {
        if let id = activeID, let socket = runtimes[id]?.socket { send(socket, ["t": "forget"]) }
        let connected = activeID.flatMap { device($0)?.udid }
        if paired.contains(where: { $0 != connected }) { forgetPending = true }
        replaceKey()
        for d in devices {
            update(d.id) { $0.error = nil }
            disconnect(d.id)
        }
        note("Forgot all pairings; iPads will ask to pair again")
    }

    // MARK: Uninstall

    /// Removes what the app keeps on this Mac (preferences, including the pairing
    /// key; the login item; the Accessibility permission), moves the app to the
    /// Trash and quits. Preferences are erased last, so if the app can't be
    /// moved, pairings and settings are still there.
    func uninstall() async {
        guard !uninstalling else { return }
        uninstalling = true
        uninstallError = nil
        defer { uninstalling = false }

        let app = Bundle.main.bundleURL
        guard let bundleID = Bundle.main.bundleIdentifier,
              FileManager.default.isDeletableFile(atPath: app.path) else {
            uninstallError = "macOS won't let the app be moved from where it is. Move it to Applications, open it there and try again."
            return
        }

        // requiresApproval: still registered, but switched off in System Settings.
        let loginStatus = SMAppService.mainApp.status
        let wasLoginItem = loginStatus == .enabled
        if wasLoginItem || loginStatus == .requiresApproval {
            do {
                try await SMAppService.mainApp.unregister()
            } catch where wasLoginItem {
                uninstallError = "Couldn't turn off Open at login: \(error.localizedDescription)"
                return
            } catch {
                // Already switched off, so it can't start anything: carry on.
            }
        }

        let wasPaused = paused
        setPaused(true)                            // also lets go of the button
        Accessibility.reset(bundleID: bundleID)    // while macOS can still look the app up by its id

        do {
            // Not NSWorkspace.recycle, which may go through Finder and refuse an open app.
            try FileManager.default.trashItem(at: app, resultingItemURL: nil)
        } catch {
            if wasLoginItem { try? SMAppService.mainApp.register() }
            setPaused(wasPaused)
            uninstallError = "Couldn't move the app to the Trash: \(error.localizedDescription)"
            return
        }

        forgetAllPairings()                        // a connected iPad erases its key too
        try? await Task.sleep(for: .milliseconds(300))   // let that message out
        SavedData.erase(bundleID: bundleID,
                        appName: Bundle.main.executableURL?.lastPathComponent ?? "PencilTrackpadMac")
        exit(0)   // not terminate(): AppKit can write preferences again on the way out
    }

    func dismissForgetNotice() {
        forgetPending = false
    }

    /// Makes a new key, so every copy of the old one stops working.
    private func replaceKey() {
        key = Pairing.newKey()
        UserDefaults.standard.set(key, forKey: "pairKey")
        UserDefaults.standard.removeObject(forKey: "replaceKey")
        paired = []
        UserDefaults.standard.set(paired, forKey: "paired")
    }

    func name(_ id: Int) -> String {
        guard let d = device(id) else { return "iPad" }
        return names[d.udid] ?? d.appName ?? "iPad"
    }

    // MARK: USB devices

    private func watchUSB() async {
        while !Task.isCancelled {
            if let socket = await Usbmux.listen() {
                usbOK = true
                while let event = await Usbmux.nextEvent(socket) {
                    switch event {
                    case let .attached(id, udid, usb):
                        if usb && device(id) == nil { addDevice(id, udid: udid) }
                    case let .detached(id):
                        removeDevice(id)
                    case .other:
                        break
                    }
                }
            }
            usbOK = false
            for d in devices { removeDevice(d.id) }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func addDevice(_ id: Int, udid: String) {
        devices.append(DeviceInfo(id: id, udid: udid))
        let rt = Runtime()
        runtimes[id] = rt
        rt.probe = Task { [weak self] in await self?.probeLoop(id) }
    }

    private func removeDevice(_ id: Int) {
        if let rt = runtimes[id] {
            rt.probe?.cancel()
            if device(id)?.state == .connected { note("\(name(id)) unplugged") }
            disconnect(id)
        }
        runtimes[id] = nil
        devices.removeAll { $0.id == id }
    }

    /// Checks whether the app is open by connecting briefly and reading its
    /// hello (no session is started on the iPad).
    private func probeLoop(_ id: Int) async {
        while let rt = runtimes[id], !Task.isCancelled {
            var wait = 0.5
            if !rt.busy, let d = device(id), [.checking, .noApp, .ready].contains(d.state) {
                let open = await probe(id, rt)
                guard runtimes[id] != nil else { return }
                if let d = device(id), [.checking, .noApp, .ready].contains(d.state) {
                    update(id) { $0.state = open ? .ready : .noApp }
                }
                wait = open ? 2.5 : 1.5
                if open, autoConnect, let d = device(id), d.state == .ready, paired.contains(d.udid),
                   activeID == nil, d.error == nil, !rt.noAuto, !limiter.isBlocked {
                    startSession(id, auto: true)
                }
            }
            try? await Task.sleep(for: .seconds(wait))
        }
    }

    private func probe(_ id: Int, _ rt: Runtime) async -> Bool {
        rt.busy = true
        defer { rt.busy = false }
        guard case let .connected(socket) = await Usbmux.connect(device: id, port: Self.appPort) else {
            return false
        }
        defer { socket.close() }
        guard let hello = await readMessage(socket, timeout: 1.5), hello["t"] as? String == "hello" else {
            return false
        }
        if let n = hello["name"] as? String { update(id) { $0.appName = String(n.prefix(40)) } }
        return true
    }

    // MARK: Sessions

    private func startSession(_ id: Int, auto: Bool) {
        guard let rt = runtimes[id] else { return }
        if let other = activeID, other != id { disconnect(other) }
        rt.cancel = false
        rt.auto = auto
        update(id) { $0.state = .connecting; $0.error = nil }
        Task { [weak self] in await self?.runSession(id) }
    }

    private func disconnect(_ id: Int) {
        guard let rt = runtimes[id] else { return }
        rt.cancel = true
        if pairingRequest?.deviceID == id { answerPair(false) }
        rt.socket?.close()
    }

    private func runSession(_ id: Int) async {
        guard let rt = runtimes[id] else { return }
        while rt.busy { try? await Task.sleep(for: .milliseconds(50)) }   // let a probe finish
        guard !rt.cancel, runtimes[id] != nil else {
            update(id) { $0.state = .ready }
            return
        }
        rt.busy = true
        guard case let .connected(socket) = await Usbmux.connect(device: id, port: Self.appPort) else {
            rt.busy = false
            update(id) { $0.state = .noApp }
            return
        }
        rt.socket = socket
        await session(id, socket, rt)
        socket.close()
        rt.socket = nil
        rt.busy = false
        if activeID == id {
            activeID = nil
            mouse.release()
            note("Disconnected from \(name(id))")
        }
        update(id) { $0.state = .ready }   // the prober corrects this if the app closed
    }

    private func session(_ id: Int, _ socket: MuxSocket, _ rt: Runtime) async {
        guard let hello = await readMessage(socket, timeout: 5), hello["t"] as? String == "hello" else {
            if !rt.cancel { update(id) { $0.error = "The app didn't respond" } }
            return
        }
        if let n = hello["name"] as? String { update(id) { $0.appName = String(n.prefix(40)) } }
        if limiter.isBlocked {
            let message = "Too many failed attempts. Try again in a few minutes."
            update(id) { $0.error = message }
            send(socket, ["t": "error", "code": "locked", "msg": message])
            return
        }

        var nonce = Pairing.newNonce()
        send(socket, ["t": "challenge", "nonce": nonce])
        var reply = await readMessage(socket, timeout: 5)

        if reply?["t"] as? String == "pair" {
            // A paired iPad that asks again has forgotten its key. It can't prove
            // that, so only unlist it now and replace the key once you approve.
            if let udid = device(id)?.udid, paired.contains(udid) {
                setPaired(udid, false)
                UserDefaults.standard.set(true, forKey: "replaceKey")
                if rt.auto {                                    // don't pop up a request you didn't ask for
                    note("\(name(id)) forgot its pairing")
                    return
                }
            }
            let approved = await askPair(id)
            guard approved else {
                if rt.cancel || socket.isClosed { return }      // you clicked Cancel / unplugged
                update(id) { $0.error = "Pairing wasn't approved" }
                send(socket, ["t": "error", "code": "declined", "msg": "Pairing wasn't approved on the Mac."])
                return
            }
            if UserDefaults.standard.bool(forKey: "replaceKey") { replaceKey() }
            update(id) { $0.state = .connecting }
            send(socket, ["t": "paired", "key": key])
            nonce = Pairing.newNonce()
            send(socket, ["t": "challenge", "nonce": nonce])
            reply = await readMessage(socket, timeout: 5)
        }

        guard let reply else { return }                         // app went away: not a failed proof
        guard reply["t"] as? String == "auth", let mac = reply["mac"] as? String,
              Pairing.isValid(proof: mac, key: key, nonce: nonce) else {
            if limiter.fail() { note("Too many failed attempts; refusing connections for 5 min") }
            if let udid = device(id)?.udid { setPaired(udid, false) }
            update(id) { $0.error = "The iPad has an old pairing. Click Connect to pair again." }
            send(socket, ["t": "error", "code": "badkey", "msg": "This Mac's pairing changed. Pair again."])
            return
        }
        limiter.reset()
        if let udid = device(id)?.udid { setPaired(udid, true) }

        if let other = activeID, other != id { disconnect(other) }
        activeID = id
        forgetPending = false
        update(id) { $0.state = .connected }
        note("Connected to \(name(id))")
        send(socket, ["t": "ok", "paused": paused, "aspect": mouse.mainDisplayAspect])

        while let line = await socket.readLine() {
            guard activeID == id else { return }
            guard let msg = json(line) else { continue }
            if msg["t"] as? String == "forget" {                // this iPad has already proved it has the key
                forgetAllPairings()
                return
            }
            if !paused { apply(msg) }
        }
    }

    private func askPair(_ id: Int) async -> Bool {
        guard let d = device(id) else { return false }
        answerPair(false)                                       // only one request at a time
        let request = PairingRequest(deviceID: id, name: name(id), short: d.short)
        pairingRequest = request
        update(id) { $0.state = .pairing }
        let approved = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            pairContinuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                if self?.pairingRequest?.id == request.id { self?.answerPair(false) }
            }
        }
        note(approved ? "Paired with \(name(id))" : "Pairing with \(name(id)) declined")
        return approved
    }

    private func apply(_ msg: [String: Any]) {
        switch msg["t"] as? String {
        case "move": mouse.move(dx: Self.num(msg["dx"]), dy: Self.num(msg["dy"]))
        case "abs":
            if let x = Self.unit(msg["x"]), let y = Self.unit(msg["y"]) { mouse.moveTo(nx: x, ny: y) }
        case "path":
            let values = (msg["p"] as? [Any] ?? []).prefix(Mouse.maxPath * 2)
            let absolute = msg["abs"] as? Bool ?? false
            let points = stride(from: 0, to: values.count - 1, by: 2).compactMap { i -> CGPoint? in
                if absolute {
                    guard let x = Self.unit(values[i]), let y = Self.unit(values[i + 1]) else { return nil }
                    return CGPoint(x: x, y: y)
                }
                return CGPoint(x: Self.num(values[i]), y: Self.num(values[i + 1]))
            }
            mouse.play(points, absolute: absolute, interval: Self.num(msg["ms"]) / 1000)
        case "down": mouse.down()
        case "up": mouse.up()
        case "click": mouse.click()
        case "rclick": mouse.rightClick()
        case "scroll": mouse.scroll(dx: Self.num(msg["dx"]), dy: Self.num(msg["dy"]))
        default: break
        }
    }

    // MARK: Helpers

    private func watchAccessibility() async {
        while !Task.isCancelled {
            // Not while uninstalling: asking could put the app back in macOS's list.
            if !uninstalling {
                let trusted = Accessibility.isTrusted
                if trusted != axTrusted { axTrusted = trusted }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func device(_ id: Int) -> DeviceInfo? {
        devices.first { $0.id == id }
    }

    private func update(_ id: Int, _ change: (inout DeviceInfo) -> Void) {
        guard let i = devices.firstIndex(where: { $0.id == id }) else { return }
        change(&devices[i])
    }

    private func setPaired(_ udid: String, _ value: Bool) {
        if value, !paired.contains(udid) { paired.append(udid) }
        if !value { paired.removeAll { $0 == udid } }
        UserDefaults.standard.set(paired, forKey: "paired")
    }

    private func note(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .shortened)
        lastEvent = "\(time) · \(text)"
        print(lastEvent ?? "")
    }

    private func readMessage(_ socket: MuxSocket, timeout: Double) async -> [String: Any]? {
        guard let line = await socket.readLine(timeout: timeout) else { return nil }
        return json(line) ?? [:]
    }

    private func json(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func send(_ socket: MuxSocket, _ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        socket.send(data + Data([0x0A]))
    }

    private static func num(_ value: Any?) -> Double {
        guard let d = (value as? NSNumber)?.doubleValue, d.isFinite else { return 0 }
        return min(max(d, -400), 400)
    }

    private static func unit(_ value: Any?) -> Double? {
        guard let d = (value as? NSNumber)?.doubleValue, d.isFinite else { return nil }
        return min(max(d, 0), 1)
    }
}
