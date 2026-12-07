import ServiceManagement
import SwiftUI

@main
struct BoseControlApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var store = HeadphoneStore(demo: CommandLine.arguments.contains("--demo"))
    @StateObject private var volume = VolumeControl()
    @AppStorage("showInMenuBar") private var showInMenuBar = true

    var body: some Scene {
        Window("Bose Control", id: "main") {
            MainView(store: store, volume: volume)
        }
        .windowResizability(.contentSize)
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
            SettingsView(store: store, showInMenuBar: $showInMenuBar)
        }

        MenuBarExtra(isInserted: $showInMenuBar) {
            MenuBarPanel(store: store, volume: volume)
        } label: {
            Image(nsImage: menuBarIcon(store.headphones == nil ? "speaker.wave.2.fill" : "headphones"))
        }
        .menuBarExtraStyle(.window)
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

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.enableOnFirstLaunch()
        let event = NSAppleEventManager.shared().currentAppleEvent
        if event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            startInBackground()
        }
    }

    /// At login, show only the menu bar icon until a window is opened.
    private func startInBackground() {
        NSApp.windows.first { $0.identifier?.rawValue == "main" }?.close()
        // Without the menu bar icon, the Dock is the only way to reach the app.
        guard UserDefaults.standard.object(forKey: "showInMenuBar") as? Bool ?? true else { return }
        NSApp.setActivationPolicy(.accessory)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowOpened), name: NSWindow.didBecomeKeyNotification, object: nil)
    }

    @objc private func windowOpened(_ notification: Notification) {
        // The menu bar panel has no title bar.
        guard (notification.object as? NSWindow)?.styleMask.contains(.titled) == true else { return }
        NSApp.setActivationPolicy(.regular)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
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

private extension HeadphoneStore {
    /// Whether the Mac’s sound is playing on these headphones.
    func isOutput(of volume: VolumeControl) -> Bool { headphones != nil && address == volume.outputAddress }
}

// MARK: - Settings and menus

private struct SettingsView: View {
    @ObservedObject var store: HeadphoneStore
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
            Section {
                Toggle("Open at Login", isOn: Binding(get: { LoginItem.isEnabled }, set: {
                    LoginItem.set($0)
                    store.objectWillChange.send()  // Show the status macOS reports.
                }))
                Toggle("Show in Menu Bar", isOn: $showInMenuBar)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 420)
    }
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
                    openWindow(id: "main")
                    NSApp.activate()
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 310)
        .background(VolumeKeys { up in
            volume.step(up: up, steps: store.isOutput(of: volume) ? store.headphones?.volumeSteps : nil)
        })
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
