import SwiftUI

// Pencil Trackpad (USB): the iPad side. Reads Apple Pencil / finger input and
// sends it over the USB cable to agent.py on the Mac. See README.md.

enum Defaults {
    static var values: [String: Any] {
        [
            "speed": 1.5,           // pointer speed multiplier
            "accel": 0.6,           // extra speed for fast movements
            "pressure": 0.35,       // Pencil pressure (0–1) that holds the button in drag mode
            "scroll": 1.0,          // scroll speed
            "invertScroll": false,
            "mode": "auto",         // "auto" | "hover" | "drag"
            "orientation": "auto",  // "auto" | "landscape" | "portrait"
            "positioning": "relative",  // "relative" (trackpad) | "absolute" (drawpad)
            "keepAspect": true,         // drawpad keeps the Mac screen's proportions
            "areaSize": 1.0,            // drawpad area as a fraction of the iPad (0.3–1)
            "squeezeAction": "rightClick",   // Apple Pencil Pro squeeze
            "tapAction": "dragLock",         // Apple Pencil double-tap
        ]
    }
}

/// Screen orientation lock. iPadOS only honours it when the app has
/// "Requires full screen" ticked (target > General > Deployment Info).
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var mask: UIInterfaceOrientationMask = .all

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.mask
    }

    static func apply(_ setting: String) {
        switch setting {
        case "landscape": mask = .landscape
        case "portrait": mask = [.portrait, .portraitUpsideDown]
        default: mask = .all
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        }
    }
}

@main
struct PencilTrackpadApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var link = MacLink()
    @AppStorage("orientation") private var orientation = "auto"
    @Environment(\.scenePhase) private var scenePhase

    init() {
        UserDefaults.standard.register(defaults: Defaults.values)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(link)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true   // don't auto-lock while in use
                AppDelegate.apply(orientation)
                link.start()
            case .background:
                UIApplication.shared.isIdleTimerDisabled = false
                link.stop()
            default:
                break
            }
        }
        .onChange(of: orientation) { _, value in
            AppDelegate.apply(value)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var link: MacLink
    @AppStorage("mode") private var mode = "auto"
    @AppStorage("positioning") private var positioning = "relative"
    @State private var showSettings = false

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(white: 0.11), Color(white: 0.05)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            TrackpadRepresentable(link: link)
                .ignoresSafeArea()

            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Circle().fill(link.status.color).frame(width: 9, height: 9)
                    Text(link.status.text)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if link.hoverDetected || mode != "auto" {
                        Text("· " + modeLabel).font(.footnote).foregroundStyle(.tertiary)
                    }
                    if positioning == "absolute" {
                        Text("· drawpad").font(.footnote).foregroundStyle(.tertiary)
                    }
                    if link.dragLocked {
                        Text("· drag locked").font(.footnote.weight(.semibold)).foregroundStyle(.blue)
                    }
                    if link.localPaused {
                        Text("· input paused").font(.footnote.weight(.semibold)).foregroundStyle(.orange)
                    }
                }
                .allowsHitTesting(false)          // touches here still reach the trackpad
                Spacer(minLength: 0)
                if link.localPaused {             // works whatever the Pencil gestures are set to
                    Button("Resume input") { link.setLocalPaused(false) }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                }
                Button("Settings") { showSettings = true }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            if !link.status.isReady {
                VStack(spacing: 6) {
                    Spacer()
                    Text("Pencil or one finger: move · tap: click · press harder (Pencil): drag\n"
                         + "two fingers: scroll · two-finger tap: right-click")
                        .multilineTextAlignment(.center)
                }
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 24)
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .sheet(isPresented: $showSettings) {
            SettingsView().environmentObject(link)
        }
    }

    private var modeLabel: String {
        mode == "drag" ? "drag to move" : "hover to move"
    }
}

struct SettingsView: View {
    @EnvironmentObject private var link: MacLink
    @Environment(\.dismiss) private var dismiss
    @AppStorage("speed") private var speed = 1.5
    @AppStorage("accel") private var accel = 0.6
    @AppStorage("pressure") private var pressure = 0.35
    @AppStorage("scroll") private var scroll = 1.0
    @AppStorage("invertScroll") private var invertScroll = false
    @AppStorage("mode") private var mode = "auto"
    @AppStorage("orientation") private var orientation = "auto"
    @AppStorage("positioning") private var positioning = "relative"
    @AppStorage("keepAspect") private var keepAspect = true
    @AppStorage("areaSize") private var areaSize = 1.0
    @AppStorage("squeezeAction") private var squeezeAction = "rightClick"
    @AppStorage("tapAction") private var tapAction = "dragLock"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Positioning", selection: $positioning) {
                        Text("Trackpad").tag("relative")
                        Text("Drawpad").tag("absolute")
                    }
                    if positioning == "absolute" {
                        Toggle("Keep screen proportions", isOn: $keepAspect)
                        HStack {
                            Text("Area size")
                            Slider(value: $areaSize, in: 0.3...1)
                            Text("\(Int((areaSize * 100).rounded()))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .trailing)
                        }
                    } else {
                        slider("Speed", $speed, 0.3...5, "%.1f")
                        slider("Acceleration", $accel, 0...2, "%.1f")
                    }
                } header: {
                    Text("Pointer")
                } footer: {
                    Text("Trackpad moves the cursor by how far you slide. Drawpad maps the iPad to the Mac's "
                         + "main display, so each spot on the iPad is a fixed spot on the screen, like a drawing tablet. "
                         + "A smaller area size makes a smaller patch of the iPad cover the whole screen.")
                }
                Section {
                    Picker("Mode", selection: $mode) {
                        Text("Auto").tag("auto")
                        Text("Hover to move").tag("hover")
                        Text("Drag to move").tag("drag")
                    }
                    slider("Press to drag", $pressure, 0.1...0.9, "%.2f")
                } header: {
                    Text("Apple Pencil")
                } footer: {
                    Text("Hover to move: hold the Pencil just above the screen to move; touch to click or drag. "
                         + "Drag to move: slide to move, tap to click, press harder to drag. "
                         + "Auto switches to hover once it sees the Pencil hovering.")
                }
                Section {
                    Picker("Squeeze", selection: $squeezeAction) { pencilActions }
                    Picker("Double-tap", selection: $tapAction) { pencilActions }
                } header: {
                    Text("Pencil gestures")
                } footer: {
                    Text("Squeeze needs Apple Pencil Pro; double-tap works with Pencil Pro and 2nd generation. "
                         + "Drag lock holds the mouse button until the next gesture, for dragging windows or long selections.")
                }
                Section {
                    Picker("Orientation", selection: $orientation) {
                        Text("Follow iPad").tag("auto")
                        Text("Landscape").tag("landscape")
                        Text("Portrait").tag("portrait")
                    }
                } header: {
                    Text("Screen")
                } footer: {
                    Text("Locks the trackpad horizontal or vertical even when the iPad is turned.")
                }
                Section("Scrolling") {
                    slider("Speed", $scroll, 0.2...4, "%.1f")
                    Toggle("Reverse direction", isOn: $invertScroll)
                }
                Section {
                    Button("Forget pairing with Mac", role: .destructive) {
                        link.forgetKey()
                        dismiss()
                    }
                } footer: {
                    Text("The next connection will ask you to approve pairing in the Mac's terminal again.")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder
    private var pencilActions: some View {
        Text("Right-click").tag("rightClick")
        Text("Click").tag("click")
        Text("Drag lock").tag("dragLock")
        Text("Switch hover / drag mode").tag("toggleMode")
        Text("Pause input").tag("pause")
        Text("Nothing").tag("none")
    }

    private func slider(_ title: String, _ value: Binding<Double>,
                        _ range: ClosedRange<Double>, _ format: String) -> some View {
        HStack {
            Text(title)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}
