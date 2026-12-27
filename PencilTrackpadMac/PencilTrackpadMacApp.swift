import ServiceManagement
import SwiftUI

// Pencil Trackpad for Mac: a menu bar app that lists iPads plugged in over
// USB with the Pencil Trackpad app open, and turns the one you connect into
// a trackpad for this Mac. See README.md.

@main
struct PencilTrackpadMacApp: App {
    @StateObject private var agent = Agent()

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(agent)
        } label: {
            Image(systemName: "applepencil")
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuView: View {
    @EnvironmentObject private var agent: Agent
    @State private var editingID: Int?
    @State private var draftName = ""
    @State private var confirmForget = false
    @State private var confirmUninstall = false
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if !agent.axTrusted {
                Banner(title: "Allow cursor control",
                       text: "Turn on Pencil Trackpad in Accessibility settings.",
                       button: "Open Settings") { Accessibility.openSettings() }
            }
            if !agent.usbOK {
                Banner(title: "Can't see USB devices",
                       text: "Try unplugging and replugging the iPad.")
            }
            if agent.isLocked {
                Banner(title: "Connections paused",
                       text: "Too many failed pairing checks. Try again in a few minutes.")
            }
            if agent.forgetPending {
                Banner(title: "Only cleared on this Mac",
                       text: "A paired iPad isn't connected, so it still has its old key. The key no longer works, "
                           + "and the iPad erases it the next time you click Connect.",
                       button: "OK") { agent.dismissForgetNotice() }
            }
            if let request = agent.pairingRequest {
                pairingCard(request)
            }

            Text("IPADS")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if agent.visibleDevices.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "ipad")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("No iPads ready").font(.subheadline.weight(.semibold))
                    Text("Plug in your iPad and open Pencil Trackpad on it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else {
                ForEach(agent.visibleDevices) { device in
                    deviceRow(device)
                }
            }
            if agent.otherCount > 0 {
                Text(agent.otherCount == 1
                     ? "1 other device is plugged in. Open Pencil Trackpad on it to see it here."
                     : "\(agent.otherCount) other devices are plugged in. Open Pencil Trackpad on them to see them here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            Toggle("Auto-connect to paired iPads", isOn: $agent.autoConnect)
            Toggle("Open at login", isOn: loginBinding)
            if let last = agent.lastEvent {
                Text(last)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Divider()
            if let error = agent.uninstallError {
                Banner(title: "Couldn't uninstall", text: error)
            }
            if confirmUninstall {
                uninstallCard
            } else {
                footer
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "applepencil")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(LinearGradient(colors: [Color(red: 0.29, green: 0.64, blue: 1.0),
                                                      Color(red: 0.04, green: 0.38, blue: 0.84)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                )
            VStack(alignment: .leading, spacing: 1) {
                Text("Pencil Trackpad").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Toggle("Input", isOn: Binding(get: { !agent.paused }, set: { agent.setPaused(!$0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Turn off to ignore the iPad without disconnecting")
        }
    }

    private var statusText: String {
        if let name = agent.activeName {
            return agent.paused ? "Input off · \(name)" : "Connected to \(name)"
        }
        return agent.visibleDevices.isEmpty ? "No iPads ready" : "Not connected"
    }

    private var statusColor: Color {
        guard agent.activeID != nil else { return .secondary }
        return agent.paused ? .orange : .green
    }

    private func pairingCard(_ request: PairingRequest) -> some View {
        VStack(spacing: 8) {
            Label("Pair with “\(request.name)” (•••• \(request.short))?", systemImage: "link")
                .font(.subheadline.weight(.semibold))
            Text("Only approve if you just clicked Connect and Pencil Trackpad is open on this iPad.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button { agent.answerPair(false) } label: {
                    Text("Don't pair").frame(maxWidth: .infinity)
                }
                Button { agent.answerPair(true) } label: {
                    Text("Pair").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
    }

    private func deviceRow(_ d: DeviceInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "ipad")
                .font(.system(size: 22))
                .foregroundStyle(d.state == .connected ? Color.green : Color.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                if editingID == d.id {
                    TextField("Name", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            agent.rename(d.id, to: draftName)
                            editingID = nil
                        }
                        .onExitCommand { editingID = nil }
                } else {
                    HStack(spacing: 4) {
                        Text(agent.name(d.id)).font(.body.weight(.semibold)).lineLimit(1)
                        Button {
                            draftName = agent.name(d.id)
                            editingID = d.id
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tertiary)
                        .help("Rename")
                    }
                }
                Text(detail(d)).font(.caption).foregroundStyle(.secondary)
                if let error = d.error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            actionButton(d)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(d.state == .connected ? Color.green.opacity(0.5) : Color.clear))
    }

    private func detail(_ d: DeviceInfo) -> String {
        let id = "•••• \(d.short)"
        switch d.state {
        case .ready: return (agent.paired.contains(d.udid) ? "Paired" : "Not paired yet") + " · " + id
        case .connecting: return "Connecting… · " + id
        case .pairing: return "Waiting for approval · " + id
        case .connected: return "Connected over USB · " + id
        case .checking, .noApp: return id
        }
    }

    @ViewBuilder
    private func actionButton(_ d: DeviceInfo) -> some View {
        switch d.state {
        case .connected:
            Button("Disconnect") { agent.userDisconnect(d.id) }
        case .ready:
            Button("Connect") { agent.connect(d.id) }
                .buttonStyle(.borderedProminent)
        default:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Button("Cancel") { agent.userDisconnect(d.id) }
            }
        }
    }

    private var uninstallCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Uninstall Pencil Trackpad?").font(.subheadline.weight(.semibold))
            Text("This erases your pairings, iPad names and settings on this Mac, "
                 + "then moves the app to the Trash and quits. A connected iPad forgets its pairing too.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { confirmUninstall = false }
                Button("Uninstall", role: .destructive) {
                    Task {
                        await agent.uninstall()        // returns only if it failed
                        confirmUninstall = false
                        openAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
            }
            .disabled(agent.uninstalling)
        }
    }

    private var footer: some View {
        HStack {
            if confirmForget {
                Text("Forget all pairings?").font(.caption)
                Spacer()
                Button("Cancel") { confirmForget = false }
                Button("Forget", role: .destructive) {
                    agent.forgetAllPairings()
                    confirmForget = false
                }
            } else {
                Menu("More") {
                    Button("Forget all pairings…") { confirmForget = true }
                    Button("Uninstall…") { confirmUninstall = true }
                }
                .fixedSize()
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
    }

    private var loginBinding: Binding<Bool> {
        Binding(get: { openAtLogin }, set: { on in
            do {
                if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                print("Open at login:", error)
            }
            openAtLogin = SMAppService.mainApp.status == .enabled
        })
    }
}

struct Banner: View {
    let title: String
    let text: String
    var button: String?
    var action: (() -> Void)?

    init(title: String, text: String, button: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.text = text
        self.button = button
        self.action = action
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption.weight(.semibold))
                Text(text).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let button, let action {
                Button(button, action: action).controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }
}
