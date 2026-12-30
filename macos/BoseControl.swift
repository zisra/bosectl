import ServiceManagement
import SwiftUI

@main
struct BoseControlApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var store = HeadphoneStore.shared
    @StateObject private var volume = VolumeControl(store: .shared)
    @AppStorage("showInMenuBar") private var showInMenuBar = true

    var body: some Scene {
        Window("Bose Control", id: "main") {
            MainView(store: store, volume: volume)
        }
        .windowResizability(.contentSize)
        .handlesExternalEvents(matching: [])  // Links act in the background; see AppDelegate.
        .commands {
            CommandMenu("Headphones") {
                ModeButtons(store: store)
                Divider()
                Button("Refresh", action: store.refresh)
                    .keyboardShortcut("r")
                    .disabled(store.demo)
            }
        }

        Settings {
            SettingsView(store: store, volume: volume, showInMenuBar: $showInMenuBar)
        }

        MenuBarExtra(isInserted: $showInMenuBar) {
            MenuBarPanel(store: store, volume: volume)
        } label: {
            MenuBarIcon(store: store, volume: volume)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.enableOnFirstLaunch()
        updateDockIcon()
        NotificationCenter.default.addObserver(self, selector: #selector(updateDockIcon),
                                               name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
        // Sent by macos/raycast/turn-off.sh.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(turnOffRequested), name: .init("org.bosectl.BoseControl.turnOff"),
            object: nil, suspensionBehavior: .deliverImmediately)
        // A background launch leaves the dashboard closed.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let isLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if isLogin || event?.eventID == AEEventID(kAEGetURL) || CommandLine.arguments.contains("--menu-bar-only") {
            NSApp.windows.first { $0.identifier?.rawValue == "main" }?.close()
        }
    }

    @MainActor @objc private func turnOffRequested() { HeadphoneStore.shared.powerOff() }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(HeadphoneStore.shared.open)
    }

    /// Keep a way to reopen the app if the menu bar icon is disabled.
    @objc private func updateDockIcon() {
        let showInMenuBar = UserDefaults.standard.object(forKey: "showInMenuBar") as? Bool ?? true
        let policy: NSApplication.ActivationPolicy = showInMenuBar ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Bring the requested window forward without changing the app’s activation policy.
@MainActor
private func bringForward(_ openWindow: () -> Void) {
    openWindow()
    NSApp.activate()
}

private enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Couldn’t change the login item: %@", error.localizedDescription)
        }
        // macOS asks for approval here if the item was turned off in System Settings.
        if enabled && !isEnabled { SMAppService.openSystemSettingsLoginItems() }
    }

    /// Only the installed copy, so development builds don’t add themselves.
    static func enableOnFirstLaunch() {
        let key = "didSetUpLoginItem"
        guard Bundle.main.bundlePath.hasPrefix("/Applications/"), !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }
}

// MARK: - Main window

private struct MainView: View {
    @ObservedObject var store: HeadphoneStore
    @ObservedObject var volume: VolumeControl

    var body: some View {
        Form {
            Section(store.isOutput(of: volume) ? "Volume" : volume.outputName) { VolumeRow(volume: volume) }
            if let device = store.headphones {
                controls(device)
            } else {
                disconnected
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 420)
        .navigationTitle(store.headphones?.title ?? "Bose Control")
        .navigationSubtitle(store.headphones?.battery.map { "\($0)% battery" } ?? "")
        .toolbar {
            SettingsLink { Label("Settings", systemImage: "gearshape") }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refreshQuietly()
        }
    }

    @ViewBuilder
    private func controls(_ device: Headphones) -> some View {
        if let message = store.message {
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        } else if !device.unavailable.isEmpty {
            Label("Couldn’t read: \(device.unavailable.formatted()).", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        }
        if let modes = device.profiles {
            Section { ModePicker(modes: modes, selection: device.mode, store: store) }
        }
        if let audio = device.audio {
            noiseControl(audio)
        }
        if let anr = device.anr {
            Section {
                NoiseReductionPicker(current: anr, store: store)
            }
        }
        if let bands = device.eq {
            equalizer(bands)
        }
    }

    private func noiseControl(_ audio: AudioSettings) -> some View {
        Section {
            SettingToggle(title: "Noise Cancellation", control: "anc", value: audio.ancToggle, store: store)
            // The headphones count up towards transparency; show strength instead.
            LevelSlider(title: "Strength", value: 10 - audio.cncLevel, range: 0...10) {
                store.update("noise", .number(10 - $0))
            }
            .disabled(!audio.ancToggle || audio.windBlock)
            SettingToggle(title: "Wind Block", control: "wind", value: audio.windBlock, store: store)
            OptionPicker(title: "Immersive Audio", control: "spatial",
                         current: AudioSettings.spatialValues.indices.contains(audio.spatial)
                             ? AudioSettings.spatialValues[audio.spatial] : "",
                         store: store, options: [("Off", "off"), ("Still", "room"), ("Motion", "head")])
                .pickerStyle(.segmented)
        }
    }

    private func equalizer(_ bands: [EQBand]) -> some View {
        Section {
            ForEach(Array(bands.enumerated()), id: \.element.id) { index, band in
                LevelSlider(title: band.name, value: band.value, range: band.minimum...max(band.minimum, band.maximum),
                            signed: true) { value in
                    var values = bands.map(\.value)
                    values[index] = value
                    store.update("eq", .bands(values))
                }
            }
        } header: {
            HStack {
                Text("Equalizer")
                Spacer()
                Button("Reset") { store.update("eq", .bands(bands.map { _ in 0 })) }
                    .buttonStyle(.link)
                    .font(.callout)
                    .opacity(bands.allSatisfy { $0.value == 0 } ? 0 : 1)
                    .disabled(bands.allSatisfy { $0.value == 0 })
            }
        }
    }

    private var disconnected: some View {
        Section {
            LabeledContent {
                if store.isConnecting {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Connect", action: store.refresh)
                }
            } label: {
                Text(store.isConnecting ? "Looking for headphones…" : "No Bose headphones connected")
                if let message = store.message, !store.isConnecting { Text(message) }
            }
        }
    }
}

/// Round buttons like the ones Control Center uses for AirPods.
private struct ModePicker: View {
    let modes: [ListeningMode]
    let selection: Int?
    let store: HeadphoneStore

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .top), count: 4), spacing: 14) {
            ForEach(modes) { mode in
                let selected = mode.id == selection
                Button {
                    if !selected { store.update("mode", .number(mode.id)) }
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: mode.symbol)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                            .frame(width: 44, height: 44)
                            .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: Circle())
                        Text(mode.name)
                            .font(.callout)
                            .foregroundStyle(selected ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 6)
        .animation(.easeOut(duration: 0.15), value: selection)
    }
}

// MARK: - Settings and menus

private struct SettingsView: View {
    @ObservedObject var store: HeadphoneStore
    @ObservedObject var volume: VolumeControl
    @Binding var showInMenuBar: Bool

    var body: some View {
        Form {
            if let device = store.headphones {
                Section {
                    if let sidetone = device.sidetone {
                        OptionPicker(title: "Hear Your Voice on Calls", control: "sidetone", current: sidetone,
                                     store: store, options: [
                            ("Off", "off"), ("Low", "low"), ("Medium", "medium"), ("High", "high"),
                        ])
                    }
                    SettingToggle(title: "Connect to Two Devices at Once", control: "multipoint",
                                  value: device.multipoint, store: store)
                    SettingToggle(title: "Pause When Taken Off", control: "autoPause",
                                  value: device.autoPause, store: store)
                    SettingToggle(title: "Answer Calls Automatically", control: "autoAnswer",
                                  value: device.autoAnswer, store: store)
                    SettingToggle(title: "Voice Prompts", control: "prompts", value: device.prompts, store: store)
                }
                Section {
                    LabeledContent("Model", value: device.model)
                    if let firmware = device.firmware, !firmware.isEmpty {
                        LabeledContent("Firmware", value: firmware).textSelection(.enabled)
                    }
                }
            }
            if #available(macOS 14.4, *), volume.headphoneSteps != nil || (store.headphones?.volumeSteps ?? 0) > 0 {
                Section("Headphone Volume") {
                    Toggle(isOn: $volume.isFine) {
                        Text("Finer Volume Steps")
                        Text("Fills the gaps between hardware levels. macOS requires system audio access. "
                             + "Nothing is saved or sent.")
                    }
                    if volume.isFine, let issue = volume.diagnostics.issue {
                        Label {
                            switch issue {
                            case .mutedGroup:
                                Text("Vorssaint has Other / System audio muted. Bose Control uses the headphones’ own levels until you unmute that group or quit Vorssaint.")
                            case .mixer:
                                Text("Only Vorssaint is playing. Finer steps resume when another app plays audio.")
                            case .permission:
                                Text("No sound is reaching Bose Control. Check System Settings → Privacy & Security "
                                     + "→ Screen & System Audio Recording, then reopen the app.")
                            case .unavailable:
                                Text("Finer steps stopped. Turn them off and on to retry.")
                            }
                        } icon: {
                            Image(systemName: issue == .mixer || issue == .mutedGroup ? "info.circle" : "exclamationmark.triangle")
                        }
                        .font(.callout)
                    }
                }
            }
            Section {
                DisclosureGroup("Audio Diagnostics") {
                    LabeledContent("Output", value: volume.outputName)
                    LabeledContent("Route", value: volume.diagnostics.route.rawValue)
                    if volume.sampleRate > 0 {
                        LabeledContent("Sample rate", value: "\(Int(volume.sampleRate)) Hz")
                        if volume.deviceFrames > 0 {
                            LabeledContent("Device buffer", value: buffer(Int(volume.deviceFrames)))
                        }
                        if volume.diagnostics.frames > 0 {
                            LabeledContent("Processing buffer", value: buffer(volume.diagnostics.frames))
                        }
                    }
                    LabeledContent("Software gain", value: String(format: "%.2f dB", 20 * log10(volume.diagnostics.gain)))
                    if let steps = volume.headphoneSteps {
                        LabeledContent("Hardware levels", value: String(steps))
                    }
                    Text("Buffer times cover one block of samples. Bluetooth and headphone processing add delay.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Open at Login", isOn: Binding(get: { LoginItem.isEnabled }, set: {
                    LoginItem.set($0)
                    store.objectWillChange.send()  // Show the status macOS reports.
                }))
                Toggle("Show in Menu Bar", isOn: $showInMenuBar)
            }
            Section {
                DisclosureGroup("Advanced") {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Volume Limit")
                            Slider(value: Binding(get: { Double(volume.maximum) }, set: {
                                let value = Int($0.rounded())
                                if value != volume.maximum { volume.maximum = value }
                            }), in: 1...100) { Text("Volume Limit") }
                                .labelsHidden()
                                .accessibilityValue(volume.maximum == 100 ? "Off" : "\(volume.maximum)%")
                            Text(volume.maximum == 100 ? "Off" : "\(volume.maximum)%")
                                .monospacedDigit().frame(width: 38, alignment: .trailing)
                        }
                        Text("Caps the Mac’s volume on recognized Bose headphones while Bose Control runs.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 450, height: 565)
    }

    private func buffer(_ frames: Int) -> String {
        String(format: "%d frames · %.1f ms", frames, Double(frames) * 1000 / volume.sampleRate)
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var store: HeadphoneStore
    let volume: VolumeControl
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Image(nsImage: menuBarIcon(store.headphones == nil ? "speaker.wave.2.fill" : "headphones"))
            .onAppear { RightClickMenu.shared.install(items: menuItems) }
    }

    private func menuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        if let audio = store.headphones?.audio {
            items.append(ActionItem("Noise Cancellation", isOn: audio.ancToggle) {
                store.update("anc", .toggle(!audio.ancToggle))
            })
        }
        if volume.percent != nil {
            items.append(ActionItem("Mute", isOn: volume.isMuted, action: volume.toggleMute))
        }
        if store.headphones == nil {
            items.append(ActionItem("Connect Headphones", action: store.refresh))
        }
        if store.headphones?.canPowerOff == true {
            items.append(ActionItem("Turn Off Headphones", action: store.powerOff))
        }
        return items + [
            .separator(),
            ActionItem("Open Bose Control") {
                bringForward { openWindow(id: "main") }
            },
            ActionItem("Settings…", key: ",") {
                bringForward { openSettings() }
            },
            .separator(),
            ActionItem("Quit Bose Control", key: "q") { NSApp.terminate(nil) },
        ]
    }

    /// Matches the size and position of the system’s Sound icon.
    private func menuBarIcon(_ name: String) -> NSImage {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)) else { return NSImage() }
        // Symbols have more padding above than below; a point of space underneath raises them by half that.
        let size = NSSize(width: symbol.size.width, height: symbol.size.height + 1)
        let icon = NSImage(size: size, flipped: false) { _ in
            symbol.draw(in: NSRect(origin: NSPoint(x: 0, y: 1), size: symbol.size))
            return true
        }
        icon.isTemplate = true
        icon.accessibilityDescription = "Bose Control"
        return icon
    }
}

/// Shows a menu when the menu bar icon is right-clicked or Control-clicked.
/// MenuBarExtra has no support for this, so it watches for clicks on the icon’s window.
@MainActor
private final class RightClickMenu {
    static let shared = RightClickMenu()
    private var items: () -> [NSMenuItem] = { [] }
    private var monitor: Any?

    func install(items: @escaping () -> [NSMenuItem]) {
        self.items = items
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  let window = event.window, window.className.contains("StatusBar") else { return event }
            self?.show(below: window)
            return nil
        }
    }

    private func show(below window: NSWindow) {
        let menu = NSMenu()
        menu.items = items()
        menu.popUp(positioning: nil, at: NSPoint(x: window.frame.minX, y: window.frame.minY - 4), in: nil)
    }
}

private final class ActionItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", isOn: Bool = false, action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
        state = isOn ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func run() { handler() }
}

private struct MenuBarPanel: View {
    @ObservedObject var store: HeadphoneStore
    @ObservedObject var volume: VolumeControl
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // One heading is enough when the sound is playing on the headphones.
            let isOutput = store.isOutput(of: volume)
            heading(volume.outputName, battery: isOutput ? store.headphones?.battery : nil)
            VolumeRow(volume: volume, isEditable: false)
            if volume.diagnostics.issue == .mutedGroup {
                Text("Finer steps paused by Vorssaint")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let device = store.headphones {
                Divider()
                if !isOutput { heading(device.title, battery: device.battery) }
                if let modes = device.profiles {
                    ModePicker(modes: modes, selection: device.mode, store: store)
                }
                if let anr = device.anr { NoiseReductionPicker(current: anr, store: store).labelsHidden() }
            }
            Divider()
            HStack {
                Button("Open Bose Control") {
                    bringForward { openWindow(id: "main") }
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 310)
        .background(VolumeKeys(steps: volume.coarseSteps, step: volume.step))
        .onAppear(perform: store.refreshQuietly)
    }

    private func heading(_ title: String, battery: Int?) -> some View {
        HStack {
            Text(title).font(.headline).lineLimit(1)
            Spacer()
            if let battery {
                Label("\(battery)%", systemImage: battery <= 20 ? "battery.25percent" : "battery.100percent")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Battery \(battery)%")
            }
        }
    }
}

/// Menu items for switching modes, with a checkmark on the current one.
private struct ModeButtons: View {
    @ObservedObject var store: HeadphoneStore

    var body: some View {
        ForEach(Array((store.headphones?.profiles ?? []).enumerated()), id: \.element.id) { index, mode in
            Toggle(mode.name, isOn: Binding(
                get: { store.headphones?.mode == mode.id },
                set: { if $0 { store.update("mode", .number(mode.id)) } }
            ))
            .keyboardShortcut(index < 9 ? KeyboardShortcut(KeyEquivalent(Character("\(index + 1)"))) : nil)
        }
    }
}

// MARK: - Controls

private struct SettingToggle: View {
    let title: String
    let control: String
    let value: Bool?
    let store: HeadphoneStore

    var body: some View {
        if let value {
            Toggle(title, isOn: Binding(get: { value }, set: { store.update(control, .toggle($0)) }))
        }
    }
}

private struct OptionPicker: View {
    let title: String
    let control: String
    let current: String
    let store: HeadphoneStore
    let options: [(label: String, value: String)]

    var body: some View {
        Picker(title, selection: Binding(get: { current }, set: { store.update(control, .text($0)) })) {
            ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
        }
    }
}

/// QC35 models have fixed noise cancellation levels instead of modes.
private struct NoiseReductionPicker: View {
    let current: String
    let store: HeadphoneStore

    var body: some View {
        OptionPicker(title: "Noise Cancellation", control: "anr", current: current, store: store, options: [
            ("Off", "off"), ("Low", "low"), ("Wind", "wind"), ("High", "high"),
        ])
        .pickerStyle(.segmented)
    }
}

private struct LevelSlider: View {
    let title: String
    let value: Int
    let range: ClosedRange<Int>
    var signed = false
    let update: (Int) -> Void

    var body: some View {
        let text = signed && value > 0 ? "+\(value)" : "\(value)"
        LabeledContent(title) {
            HStack {
                // Rounding here instead of using `step` avoids a row of tick marks.
                Slider(value: Binding(
                    get: { Double(value) },
                    set: { if Int($0.rounded()) != value { update(Int($0.rounded())) } }
                ), in: Double(range.lowerBound)...Double(range.upperBound)) { Text(title) }
                    .labelsHidden()
                    .accessibilityValue(text)
                Text(text)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 28, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            .frame(width: 240)
        }
    }
}
