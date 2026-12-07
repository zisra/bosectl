import AudioToolbox
import SwiftUI

/// Volume of whichever output the Mac is using, headphones or not.
@MainActor
final class VolumeControl: ObservableObject {
    @Published private(set) var outputName = ""
    /// 0–100, or nil when the output has no software volume, like many HDMI displays.
    @Published private(set) var percent: Int?
    @Published private(set) var isMuted = false
    /// Bluetooth address like "00-11-22-33-44-55"; other outputs have some other identifier.
    private(set) var outputAddress = ""

    private var device = AudioObjectID(kAudioObjectUnknown)
    private var listener: AudioObjectPropertyListenerBlock?

    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let defaultOutput = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private static let volume = output(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
    private static let mute = output(kAudioDevicePropertyMute)

    private static func output(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    init() {
        var property = Self.defaultOutput
        AudioObjectAddPropertyListenerBlock(Self.system, &property, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.outputChanged() }
        }
        outputChanged()
    }

    func set(_ value: Int) {
        guard percent != nil else { return }
        let value = min(100, max(0, value))
        if isMuted && value > 0 { setMuted(false) }
        if write(Self.volume, Float32(value) / 100) { percent = value }
    }

    /// Moves one step up or down. Pass the headphones’ own number of steps to move by
    /// exactly one of them, since they ignore anything smaller; otherwise steps are 1%.
    func step(up: Bool, steps: Int?) {
        guard let percent else { return }
        if let steps, steps > 0 {
            // Bluetooth carries volume as 0–127, rounded up. The headphones round that down
            // to a step, except that anything audible is at least the first one.
            func level(_ percent: Int) -> Int {
                percent == 0 ? 0 : max(1, (percent * 127 + 99) / 100 * steps / 127)
            }
            let target = max(0, level(percent) + (up ? 1 : -1))
            set((0...100).first { level($0) >= target } ?? 100)
        } else {
            set(percent + (up ? 1 : -1))
        }
    }

    func toggleMute() { setMuted(!isMuted) }

    private func setMuted(_ muted: Bool) {
        if write(Self.mute, UInt32(muted ? 1 : 0)) { isMuted = muted }
    }

    private func outputChanged() {
        let properties = [Self.volume, Self.mute]
        if let listener {
            for var property in properties {
                AudioObjectRemovePropertyListenerBlock(device, &property, .main, listener)
            }
        }
        device = read(Self.defaultOutput, from: Self.system, AudioObjectID(kAudioObjectUnknown)) ?? 0
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        for var property in properties { AudioObjectAddPropertyListenerBlock(device, &property, .main, listener) }
        self.listener = listener

        outputAddress = readString(kAudioDevicePropertyDeviceUID).prefix { $0 != ":" }.lowercased()
        outputName = readString(kAudioObjectPropertyName)
        reload()
    }

    private func readString(_ selector: AudioObjectPropertySelector) -> String {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        var property = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value)
        return status == noErr ? (value?.takeRetainedValue() as String?) ?? "" : ""
    }

    private func reload() {
        let level = isSettable(Self.volume) ? read(Self.volume, from: device, Float32(0)) : nil
        let percent = level.map { Int(($0 * 100).rounded()) }
        if percent != self.percent { self.percent = percent }
        let muted = read(Self.mute, from: device, UInt32(0)) == 1
        if muted != isMuted { isMuted = muted }
    }

    private func isSettable(_ property: AudioObjectPropertyAddress) -> Bool {
        var property = property
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &property)
            && AudioObjectIsPropertySettable(device, &property, &settable) == noErr && settable.boolValue
    }

    private func read<T: BitwiseCopyable>(_ property: AudioObjectPropertyAddress, from object: AudioObjectID, _ initial: T) -> T? {
        var property = property
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func write<T: BitwiseCopyable>(_ property: AudioObjectPropertyAddress, _ value: T) -> Bool {
        guard isSettable(property) else { return false }
        var property = property
        var value = value
        return AudioObjectSetPropertyData(device, &property, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
    }
}

/// Mute button, slider, and percentage, which can be typed when `isEditable`.
struct VolumeRow: View {
    @ObservedObject var volume: VolumeControl
    var isEditable = true

    var body: some View {
        if let percent = volume.percent {
            HStack(spacing: 8) {
                Button(action: volume.toggleMute) {
                    Image(systemName: volume.isMuted || percent == 0 ? "speaker.slash.fill" : "speaker.wave.3.fill",
                          variableValue: Double(percent) / 100)
                        .frame(width: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(volume.isMuted ? "Unmute" : "Mute")
                Slider(value: Binding(
                    get: { Double(percent) },
                    set: { if Int($0.rounded()) != percent { volume.set(Int($0.rounded())) } }
                ), in: 0...100) { Text("Volume") }
                    .labelsHidden()
                    .accessibilityValue("\(percent)%")
                if isEditable {
                    PercentField(percent: percent, commit: volume.set)
                } else {
                    Text("\(percent)%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
        } else {
            Text("This output’s volume can’t be changed from the Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

/// Applies a typed percentage only on Return, so a half-typed number is never
/// heard. Esc or leaving the field restores the current volume.
private struct PercentField: View {
    let percent: Int
    let commit: (Int) -> Void

    private final class Draft: ObservableObject {
        @Published var text: String?
    }

    @StateObject private var draft = Draft()
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 2) {
            TextField("Volume", text: Binding(
                get: { draft.text ?? "\(percent)" },
                set: { if $0 != draft.text ?? "\(percent)" { draft.text = String($0.filter(\.isNumber).prefix(3)) } }
            ))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: 42)
            .accessibilityLabel("Volume percentage")
            .help("Press Return to apply")
            .focused($isFocused)
            .onSubmit {
                if let value = draft.text.flatMap({ Int($0) }) { commit(value) }
                draft.text = nil
                isFocused = false
            }
            .onExitCommand {
                draft.text = nil
                isFocused = false
            }
            .onChange(of: isFocused) { _, focused in
                if !focused { draft.text = nil }
            }
            Text("%").foregroundStyle(.secondary)
        }
    }
}

/// Calls `step` for the up and down arrow keys while its window has the keyboard.
struct VolumeKeys: NSViewRepresentable {
    let steps: Int?
    let step: (_ up: Bool) -> Void

    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) {
        view.step = step
        // Holding a key at full repeat speed would reach maximum volume too quickly,
        // so going from silent to full takes about five seconds.
        view.repeatInterval = 5 / Double(steps ?? 100)
    }

    final class KeyView: NSView {
        var step: ((Bool) -> Void)?
        var repeatInterval = 0.15
        private var monitor: Any?
        private var lastStep = 0.0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, [125, 126].contains(event.keyCode),
                  event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return false }
            if !event.isARepeat || event.timestamp - lastStep >= repeatInterval {
                lastStep = event.timestamp
                step?(event.keyCode == 126)
            }
            return true
        }
    }
}
