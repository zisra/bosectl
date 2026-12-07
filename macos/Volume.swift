import AudioToolbox
import SwiftUI

/// Volume of whichever output the Mac is using, headphones or not.
@MainActor
final class VolumeControl: ObservableObject {
    @Published private(set) var outputName = ""
    /// 0–100, or nil when the output has no software volume, like many HDMI displays.
    @Published private(set) var percent: Int?
    @Published private(set) var isMuted = false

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

        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: name))
        var property = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &name)
        outputName = status == noErr ? (name?.takeRetainedValue() as String?) ?? "" : ""
        reload()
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
                    HStack(spacing: 2) {
                        TextField("Volume", value: Binding(get: { percent }, set: volume.set), format: .number)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 42)
                            .accessibilityLabel("Volume percentage")
                        Text("%").foregroundStyle(.secondary)
                    }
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
