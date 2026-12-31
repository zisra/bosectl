import AudioToolbox
import Combine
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

    /// How many levels the Bose headphones in use have, or nil for any other output.
    @Published private(set) var headphoneSteps: Int?
    /// Whether to fill the gaps between the headphones’ levels by turning the sound down on the Mac.
    @Published var isFine = UserDefaults.standard.bool(forKey: "fineVolume") {
        didSet {
            UserDefaults.standard.set(isFine, forKey: "fineVolume")
            updateSoftwareVolume()
        }
    }

    @Published private(set) var diagnostics = AudioDiagnostics()
    @Published private(set) var sampleRate: Double = 0
    @Published private(set) var deviceFrames: UInt32 = 0
    @Published var maximum = (UserDefaults.standard.object(forKey: "volumeLimit") as? Int)
        .map { min(100, max(1, $0)) } ?? 100 {
        didSet {
            UserDefaults.standard.set(maximum, forKey: "volumeLimit")
            lastRejectedVolume = nil
            reload()
        }
    }

    private var lastRejectedVolume: Float?
    private var outputUID = ""
    private var scalar: Float?
    private var lastGain: Float?
    private var lastOutput: AudioObjectID?
    private var lastRate: Double = 0

    private let store: HeadphoneStore
    private var headphonesObserver: AnyCancellable?
    private var softwareVolume: Any?  // A SoftwareVolume, which needs macOS 14.4.
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var listener: AudioObjectPropertyListenerBlock?

    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let defaultOutput = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private static let volume = output(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
    private static let mute = output(kAudioDevicePropertyMute)
    private static let bufferSize = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private static let sampleRate = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func output(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    init(store: HeadphoneStore) {
        self.store = store
        var property = Self.defaultOutput
        AudioObjectAddPropertyListenerBlock(Self.system, &property, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.outputChanged() }
        }
        outputChanged()
        headphonesObserver = store.$headphones.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.reload(headphonesChanged: true) }
        }
    }

    static func limited(_ value: Int, maximum: Int, isHeadphone: Bool) -> Int {
        min(isHeadphone ? maximum : 100, max(0, value))
    }

    func set(_ value: Int) {
        guard percent != nil else { return }
        let value = Self.limited(value, maximum: maximum, isHeadphone: headphoneSteps != nil)
        let requested = Float(value) / 100
        if write(Self.volume, requested) {
            percent = value
            scalar = requested
            updateSoftwareVolume()
            if isMuted && value > 0 { setMuted(false) }
        }
    }

    /// Moves by 1%, or by one of the headphones’ own levels when smaller changes do nothing.
    func step(up: Bool) {
        guard let percent else { return }
        guard let steps = coarseSteps else { return set(percent + (up ? 1 : -1)) }
        let stops = Self.scale(steps: steps).stops
        let current = stops.last { $0 <= percent } ?? 0
        set((up ? stops.first { $0 > percent } : stops.last { $0 < current }) ?? current)
    }

    /// The headphones’ number of levels, unless the Mac is filling the gaps between them.
    var coarseSteps: Int? { isFine && diagnostics.issue == nil && supportsFineSteps ? nil : headphoneSteps }
    @Published private var supportsFineSteps = false

    /// The level from 0 to `steps` at which headphones play a volume from 0 to 1.
    private static func level(_ volume: Float, steps: Int) -> Int {
        // Bluetooth carries volume as 0–127, rounded up. The headphones round that down
        // to a step, except that anything audible is at least the first one.
        let sent = Int((volume * 127 - 0.001).rounded(.up))
        return sent <= 0 ? 0 : max(1, sent * steps / 127)
    }

    /// Rebuild the table only when the number of hardware levels changes.
    private struct Scale {
        let steps: Int
        let stops: [Int]
        let ranges: [ClosedRange<Int>?]
    }

    private static var cachedScale: Scale?

    private static func scale(steps: Int) -> Scale {
        if let cachedScale, cachedScale.steps == steps { return cachedScale }
        var ranges = [ClosedRange<Int>?](repeating: nil, count: steps + 1)
        var stops: [Int] = []
        for percent in 0...100 {
            let index = level(Float(percent) / 100, steps: steps)
            if ranges[index] == nil { stops.append(percent) }
            ranges[index] = (ranges[index]?.lowerBound ?? percent)...percent
        }
        let result = Scale(steps: steps, stops: stops, ranges: ranges)
        cachedScale = result
        return result
    }

    /// How far to turn the sound down on the Mac, so that each percentage is louder than the last.
    /// Takes the exact volume, because the volume keys also stop between whole percentages.
    static func gain(volume: Float, steps: Int) -> Float {
        // Silence uses the gain of 1%, so that raising the volume doesn’t start with a louder moment.
        guard (1...255).contains(steps), volume.isFinite else { return 1 }
        let volume = min(1, max(0.01, volume))
        let level = level(volume, steps: steps)
        guard let range = scale(steps: steps).ranges[level] else { return 1 }
        // Nothing lies below the first level, so it can spread out. Higher levels are assumed to be
        // at least 1.5 dB apart; assuming too much would make some steps go the wrong way.
        let decibels = level == 1 ? 3 : 1.5 / Float(range.count)
        // Core Audio can return a whole-percent stop a few float units below the request.
        let remaining = Float(range.upperBound) - volume * 100
        return remaining > 0.0001 ? pow(10, -decibels * remaining / 20) : 1
    }

    /// Headphones are recognized by address once their number of levels has been read, so the
    /// volume doesn’t jump while their controls are still connecting or briefly unavailable.
    private func readHeadphoneSteps() -> Int? {
        if store.demo { return nil }
        let key = "headphoneSteps"
        var known = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        if store.isOutput(of: self), let steps = store.headphones?.volumeSteps, steps > 0,
           known[outputAddress] != steps {
            known[outputAddress] = steps
            UserDefaults.standard.set(known, forKey: key)
        }
        return known[outputAddress].flatMap { (1...255).contains($0) ? $0 : nil }
    }

    private func updateSoftwareVolume() {
        guard #available(macOS 14.4, *) else { return }
        var gain: Float?
        // Calls use a lower sample rate, and are better off without the added delay.
        if isFine, sampleRate >= 44_100, percent != nil, let headphoneSteps,
           let volume = scalar, !outputUID.isEmpty {
            gain = Self.gain(volume: volume, steps: headphoneSteps)
        }
        if supportsFineSteps != (gain != nil) { supportsFineSteps = gain != nil }
        guard gain != lastGain || device != lastOutput || sampleRate != lastRate else { return }
        lastGain = gain
        lastOutput = device
        lastRate = sampleRate
        if gain == nil && softwareVolume == nil { return }
        let software = softwareVolume as? SoftwareVolume ?? SoftwareVolume { [weak self] status in
            DispatchQueue.main.async { self?.diagnostics = status }
        }
        softwareVolume = software
        software.set(gain, on: .init(id: device, uid: outputUID, sampleRate: sampleRate))
    }

    func toggleMute() { setMuted(!isMuted) }

    private func setMuted(_ muted: Bool) {
        if write(Self.mute, UInt32(muted ? 1 : 0)) { isMuted = muted }
    }

    private func outputChanged() {
        let properties = [Self.volume, Self.mute, Self.sampleRate, Self.bufferSize]
        if let listener {
            for var property in properties {
                AudioObjectRemovePropertyListenerBlock(device, &property, .main, listener)
            }
        }
        device = read(Self.defaultOutput, from: Self.system, AudioObjectID(kAudioObjectUnknown)) ?? 0
        let listener: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
            let formatChanged = UnsafeBufferPointer(start: addresses, count: Int(count)).contains {
                $0.mSelector == kAudioDevicePropertyNominalSampleRate || $0.mSelector == kAudioDevicePropertyBufferFrameSize
            }
            MainActor.assumeIsolated { self?.reload(formatChanged: formatChanged) }
        }
        for var property in properties { AudioObjectAddPropertyListenerBlock(device, &property, .main, listener) }
        self.listener = listener

        lastRejectedVolume = nil
        lastOutput = nil
        outputUID = readString(kAudioDevicePropertyDeviceUID)
        outputAddress = outputUID.prefix { $0 != ":" }.lowercased()
        outputName = readString(kAudioObjectPropertyName)
        reload(formatChanged: true, headphonesChanged: true)
    }

    private func readString(_ selector: AudioObjectPropertySelector) -> String {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        var property = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value)
        return status == noErr ? (value?.takeRetainedValue() as String?) ?? "" : ""
    }

    private func reload(formatChanged: Bool = false, headphonesChanged: Bool = false) {
        if formatChanged {
            sampleRate = read(Self.sampleRate, from: device, Float64(0)) ?? 0
            deviceFrames = read(Self.bufferSize, from: device, UInt32(0)) ?? 0
        }
        if headphonesChanged {
            let steps = readHeadphoneSteps()
            if steps != headphoneSteps { headphoneSteps = steps }
        }
        scalar = isSettable(Self.volume) ? read(Self.volume, from: device, Float32(0)) : nil
        let limit = Float(maximum) / 100
        if let level = scalar, headphoneSteps != nil, level > limit {
            // Some drivers round to a nearby hardware stop. Avoid a feedback loop.
            if lastRejectedVolume != level {
                lastRejectedVolume = level
                if write(Self.volume, limit) { scalar = limit }
            }
        } else {
            lastRejectedVolume = nil
        }
        let percent = scalar.map { Int(($0 * 100).rounded()) }
        if percent != self.percent { self.percent = percent }
        let muted = read(Self.mute, from: device, UInt32(0)) == 1
        if muted != isMuted { isMuted = muted }
        updateSoftwareVolume()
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
