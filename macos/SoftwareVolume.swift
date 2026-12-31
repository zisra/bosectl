import Accelerate
import CoreAudio
import Foundation
import os

let vorssaintBundleID = "com.vorssaint.utils"

enum MixerCompatibility {
    static func blocksFineSteps(menuBar: Bool, volumes: [String: Double], hidden: [String: String]) -> Bool {
        let group = "__other_audio__"
        return menuBar && hidden[group] == nil && volumes[group] == 0
    }

    /// Vorssaint 3.4.7 groups menu bar apps with system audio. Check only while
    /// its audio process is present. These preferences belong to Vorssaint.
    static var systemGroupMuted: Bool {
        func preference(_ key: String) -> Any? {
            CFPreferencesCopyAppValue(key as CFString, vorssaintBundleID as CFString)
        }
        guard preference("featureAvailable.mixer") as? Bool != false else { return false }
        let menuBar = UserDefaults.standard.object(forKey: "showInMenuBar") as? Bool ?? true
        return blocksFineSteps(menuBar: menuBar, volumes: preference("appVolumes") as? [String: Double] ?? [:],
                               hidden: preference("mixerHiddenApps") as? [String: String] ?? [:])
    }
}

enum VolumeIssue: Sendable {
    case permission, mixer, mutedGroup, unavailable
}

struct AudioDiagnostics: Equatable, Sendable {
    enum Route: String, Sendable {
        case direct = "Direct"
        case probe = "Checking audio access"
        case fine = "Finer steps"
        case shared = "Finer steps + Vorssaint"
        case mixer = "Vorssaint"
        case native = "Headphone levels"
    }
    var route: Route = .direct
    var gain: Float = 1
    var frames: Int = 0
    var issue: VolumeIssue?
}

/// A tap receives what other apps play to the headphones. Once audio reaches the tap,
/// Bose Control plays a quieter copy in place of the original.
@available(macOS 14.4, *)
final class SoftwareVolume: @unchecked Sendable {
    enum Route {
        case direct, fine, shared, mixer

        static func select(gain: Float?, mixerActive: Bool, hasSource: Bool) -> Route {
            // nil disables fine steps. A gain of 1 is an ordinary stop on the
            // same stream. Switching devices there breaks up continuous audio.
            guard gain != nil else { return .direct }
            guard mixerActive else { return .fine }
            // Either startup order uses the original source. Leave a standalone mix alone.
            return hasSource ? .shared : .mixer
        }

        static func exclusions(own: AudioObjectID, mixer: AudioObjectID?) -> [AudioObjectID] {
            if let mixer, mixer != own { return [own, mixer] }
            return [own]
        }
    }

    /// The sample rate is included because a change needs a new session.
    struct Output: Equatable, Sendable {
        let id: AudioObjectID
        let uid: String
        let sampleRate: Double
    }

    private struct Progress {
        var target: Float
        var enabled: Bool
        var rendered = false
        var hasSound = false
        var frames = 0
    }

    private final class Render: @unchecked Sendable {
        let progress: OSAllocatedUnfairLock<Progress>
        let firstSound: DispatchSourceUserDataAdd?
        // Only the audio thread touches these after startup.
        var playing: Bool
        var notified = false
        var current: Float

        init(gain: Float, playing: Bool, firstSound: DispatchSourceUserDataAdd?) {
            self.firstSound = firstSound
            progress = OSAllocatedUnfairLock(initialState: Progress(target: gain, enabled: playing))
            current = gain
            self.playing = playing
        }
    }

    private struct Session {
        let render: Render
        let owner: AudioObjectID
        let description: CATapDescription
        var excludedMixer: AudioObjectID?
        var tap = AudioObjectID(kAudioObjectUnknown)
        var device = AudioObjectID(kAudioObjectUnknown)
        var callback: AudioDeviceIOProcID?
    }

    // Only the render state crosses from this queue to the audio thread.
    private let queue = DispatchQueue(label: "org.bosectl.software-volume", qos: .userInitiated)
    private var session: Session?
    private var timer: DispatchSourceTimer?
    private var output: Output?
    private var gain: Float = 1
    private var stalledChecks = 0
    private var silentChecks = 0
    private let onStatus: @Sendable (AudioDiagnostics) -> Void
    private let trace = CommandLine.arguments.contains("--audio-diagnostics")
    private var status = AudioDiagnostics() {
        didSet {
            guard status != oldValue else { return }
            if trace {
                NSLog("Audio route %@, gain %.4f, frames %d", status.route.rawValue, status.gain, status.frames)
            }
            onStatus(status)
        }
    }
    private var processListener: AudioObjectPropertyListenerBlock?
    private var clients: [AudioObjectID] = []
    private var mixer: AudioObjectID?
    private var isPermitted = false

    init(onStatus: @escaping @Sendable (AudioDiagnostics) -> Void) {
        self.onStatus = onStatus
    }

    func set(_ gain: Float?, on output: Output) {
        queue.async { [self] in
            if self.output != output || gain == nil { stop() }
            guard let gain else { return }
            self.gain = gain
            if self.output == output {
                session?.render.progress.withLock { $0.target = gain }
                if session != nil && isPermitted { status.gain = gain }
                return
            }
            self.output = output
            watchProcesses()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.check() }
            self.timer = timer
            timer.resume()
        }
    }

    private func start(_ output: Output) {
        destroySession()
        guard let ownProcess = Self.ownProcess() else { return fail() }
        let firstSound = isPermitted ? nil : DispatchSource.makeUserDataAddSource(queue: queue)
        let render = Render(gain: gain, playing: isPermitted, firstSound: firstSound)
        // Wake the control queue once on the first real samples, even after a long pause.
        firstSound?.setEventHandler { [weak self, weak render] in
            guard let self, let render, self.session?.render === render, !self.isPermitted else { return }
            self.check()
        }
        firstSound?.resume()
        // Let the downstream mixer play our attenuated output without taking it back.
        let excluded = Route.exclusions(own: ownProcess, mixer: mixer)
        let tap = CATapDescription(excludingProcesses: excluded, deviceUID: output.uid, stream: 0)
        var session = Session(render: render, owner: ownProcess, description: tap, excludedMixer: mixer)
        tap.name = "Bose Control"
        tap.isPrivate = true
        // Leave the original audible until the first successful probe and whenever I/O stops.
        tap.muteBehavior = isPermitted ? .mutedWhenTapped : .unmuted
        let device: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Bose Control",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output.uid]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tap.uuid.uuidString, kAudioSubTapDriftCompensationKey: true],
            ],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        stalledChecks = 0
        silentChecks = 0
        guard AudioHardwareCreateProcessTap(tap, &session.tap) == noErr,
              AudioHardwareCreateAggregateDevice(device as CFDictionary, &session.device) == noErr else {
            destroy(session)
            return fail()
        }
        Self.reduceBuffer(on: session.device)
        guard AudioDeviceCreateIOProcIDWithBlock(&session.callback, session.device, nil, { _, input, _, output, _ in
                  Self.play(input, to: output, render)
              }) == noErr,
              AudioDeviceStart(session.device, session.callback) == noErr else {
            destroy(session)
            return fail()
        }
        self.session = session
        status = AudioDiagnostics(route: isPermitted ? .fine : .probe, gain: isPermitted ? gain : 1)
    }

    static func preferredFrames(current: UInt32, range: AudioValueRange) -> UInt32 {
        [64, 128, 256].first { (frames: UInt32) in
            frames < current && range.mMinimum <= Double(frames) && Double(frames) <= range.mMaximum
        } ?? current
    }

    /// Only request a smaller buffer on our private aggregate. The driver can decline.
    private static func reduceBuffer(on device: AudioObjectID) {
        var property = address(kAudioDevicePropertyBufferFrameSize)
        var range = address(kAudioDevicePropertyBufferFrameSizeRange)
        var current: UInt32 = 0
        var limits = AudioValueRange()
        var size = UInt32(MemoryLayout.size(ofValue: current))
        var rangeSize = UInt32(MemoryLayout.size(ofValue: limits))
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &current) == noErr,
              AudioObjectGetPropertyData(device, &range, 0, nil, &rangeSize, &limits) == noErr else { return }
        var frames = preferredFrames(current: current, range: limits)
        while frames < current {
            if AudioObjectSetPropertyData(device, &property, 0, nil, size, &frames) == noErr { return }
            // Some devices accept only a subset of the advertised range.
            limits.mMinimum = Double(frames) + 1
            frames = preferredFrames(current: current, range: limits)
        }
    }

    /// The mixer can take over before the next health check. Update the live
    /// tap as soon as Core Audio registers it, without stopping the stream.
    private func watchProcesses() {
        var property = Self.address(kAudioHardwarePropertyProcessObjectList)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let output = self.output, self.timer != nil,
                  self.refreshClients() else { return }
            if self.status.issue == .mutedGroup {
                if self.mixer == nil { self.check() }
                return
            }
            guard let session = self.session, session.excludedMixer != self.mixer else { return }
            if self.mixer != nil && MixerCompatibility.systemGroupMuted { return self.useHeadphoneLevels() }
            self.updateTap(on: output)
        }
        if AudioObjectAddPropertyListenerBlock(Self.system, &property, queue, listener) == noErr {
            processListener = listener
        }
    }

    private func updateTap(on output: Output) {
        guard var session else { return }
        session.description.processes = Route.exclusions(own: session.owner, mixer: mixer)
        session.description.muteBehavior = isPermitted ? .mutedWhenTapped : .unmuted
        var property = Self.address(kAudioTapPropertyDescription)
        var description = Unmanaged.passUnretained(session.description)
        let size = UInt32(MemoryLayout.size(ofValue: description))
        guard AudioObjectSetPropertyData(session.tap, &property, 0, nil, size, &description) == noErr
        else { return start(output) }
        session.render.progress.withLock { $0.enabled = isPermitted }
        session.excludedMixer = mixer
        self.session = session
    }

    private func stopMonitoring() {
        if let processListener {
            var property = Self.address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(Self.system, &property, queue, processListener)
            self.processListener = nil
        }
        timer?.cancel()
        timer = nil
    }

    private func stop() {
        stopMonitoring()
        destroySession()
        output = nil
        clients = []
        mixer = nil
        status = AudioDiagnostics()
    }

    private func fail() {
        stopMonitoring()
        destroySession()
        status = AudioDiagnostics(issue: .unavailable)  // Retry when toggled or the output changes.
    }

    private func destroySession() {
        if let session { destroy(session) }
        session = nil
    }

    private func destroy(_ session: Session) {
        session.render.firstSound?.cancel()
        if let callback = session.callback {
            AudioDeviceStop(session.device, callback)
            AudioDeviceDestroyIOProcID(session.device, callback)
        }
        if session.device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(session.device) }
        if session.tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(session.tap) }
    }

    private func useHeadphoneLevels() {
        destroySession()
        status = AudioDiagnostics(route: .native, issue: .mutedGroup)
    }

    private func check() {
        guard let output else { return }
        let progress = session?.render.progress.withLock { state in
            defer {
                state.rendered = false
                state.hasSound = false
            }
            return state
        }
        let hasSound = progress?.hasSound == true
        if processListener == nil || clients.isEmpty || !hasSound { _ = refreshClients() }
        if mixer != nil && MixerCompatibility.systemGroupMuted { return useHeadphoneLevels() }
        let activity = activity(on: output.id, hasSound: hasSound)
        let route = Route.select(gain: gain, mixerActive: activity.mixer, hasSource: activity.source)
        switch route {
        case .direct: return stop()
        case .mixer:
            destroySession()
            status = AudioDiagnostics(route: .mixer, issue: .mixer)
            return
        case .fine, .shared: break
        }
        guard let session, let progress else { return start(output) }
        if !isPermitted, progress.hasSound {
            // Keep the tap and its clock running across the permission probe.
            isPermitted = true
            silentChecks = 0
            status = AudioDiagnostics(route: route == .shared ? .shared : .fine, gain: gain, frames: progress.frames)
            return updateTap(on: output)
        }
        if session.excludedMixer != mixer { return updateTap(on: output) }
        if progress.frames > 0 { status.frames = progress.frames }
        if isPermitted { status.route = route == .shared ? .shared : .fine }
        let needed = activity.source
        stalledChecks = needed && !progress.rendered ? stalledChecks + 1 : 0
        if stalledChecks >= 3 { return fail() }
        silentChecks = needed && !progress.hasSound ? silentChecks + 1 : 0
        if silentChecks == 10 {
            if isPermitted {
                // Callbacks can keep arriving with zero samples after capture stops working.
                isPermitted = false
                return start(output)
            }
            status.issue = .permission
        }
        if progress.rendered, !needed {
            // Return to waiting for another app so the headphones can rest.
            guard AudioDeviceStop(session.device, session.callback) == noErr,
                  AudioDeviceStart(session.device, session.callback) == noErr else { return fail() }
        }
    }

    /// Runs on the audio thread.
    private static func play(_ input: UnsafePointer<AudioBufferList>, to output: UnsafeMutablePointer<AudioBufferList>,
                             _ render: Render) {
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        // The normal stereo path overwrites every sample. Clear only unused buffers.
        func clear(_ buffer: AudioBuffer) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        for index in outputs.indices where index != 0 { clear(outputs[index]) }
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let to = outputs.first, let destination = to.mData?.assumingMemoryBound(to: Float.self) else { return }
        guard let from = inputs.first, let source = from.mData?.assumingMemoryBound(to: Float.self)
        else { return clear(to) }
        let sourceChannels = Int(from.mNumberChannels), channels = Int(to.mNumberChannels)
        guard sourceChannels > 0, channels > 0 else { return clear(to) }
        let size = MemoryLayout<Float>.size
        let frames = min(Int(from.mDataByteSize) / size / sourceChannels, Int(to.mDataByteSize) / size / channels)
        guard frames > 0 else { return clear(to) }

        // Never wait on the audio thread. If the queue is updating the target,
        // play this buffer at the previous gain and pick up the change next time.
        let hasSound = UnsafeBufferPointer(start: source, count: frames * sourceChannels).contains { $0 != 0 }
        let target = render.progress.withLockIfAvailable { state in
            render.playing = state.enabled
            state.rendered = true
            state.frames = frames
            state.hasSound = state.hasSound || hasSound
            return state.target
        } ?? render.current
        guard render.playing else {
            if hasSound && !render.notified {
                render.notified = true
                render.firstSound?.add(data: 1)
            }
            return clear(to)
        }
        let used = frames * channels * size
        if used < Int(to.mDataByteSize) {
            memset(UnsafeMutableRawPointer(destination) + used, 0, Int(to.mDataByteSize) - used)
        }
        applyGain(source, to: destination, frames: frames, sourceChannels: sourceChannels, channels: channels,
                  from: render.current, to: target)
        render.current = target
    }

    static func applyGain(_ source: UnsafePointer<Float>, to destination: UnsafeMutablePointer<Float>,
                          frames: Int, sourceChannels: Int, channels: Int, from initial: Float, to target: Float) {
        // A short ramp smooths the edge even when Bluetooth enforces a large buffer.
        let ramp = initial == target ? 0 : min(48, frames)
        if ramp > 0 {
            let change = (target - initial) / Float(ramp)
            for frame in 0..<ramp {
                let gain = frame + 1 == ramp ? target : initial + Float(frame + 1) * change
                for channel in 0..<channels {
                    destination[frame * channels + channel] =
                        source[frame * sourceChannels + min(channel, sourceChannels - 1)] * gain
                }
            }
        }
        guard frames > ramp else { return }
        if channels == sourceChannels {
            let offset = ramp * channels
            let count = (frames - ramp) * channels
            if target == 1 {
                (destination + offset).update(from: source + offset, count: count)
            } else {
                var gain = target
                vDSP_vsmul(source + offset, 1, &gain, destination + offset, 1, vDSP_Length(count))
            }
        } else {
            for frame in ramp..<frames {
                for channel in 0..<channels {
                    destination[frame * channels + channel] =
                        source[frame * sourceChannels + min(channel, sourceChannels - 1)] * target
                }
            }
        }
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func ownProcess() -> AudioObjectID? {
        var property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            system, &property, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process)
        return status == noErr && process != kAudioObjectUnknown ? process : nil
    }

    private typealias Activity = (source: Bool, mixer: Bool)

    private static func isMixer(_ process: AudioObjectID) -> Bool {
        var property = address(kAudioProcessPropertyBundleID)
        var bundle: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: bundle))
        return AudioObjectGetPropertyData(process, &property, 0, nil, &size, &bundle) == noErr
            && bundle?.takeRetainedValue() as String? == vorssaintBundleID
    }

    private func refreshClients() -> Bool {
        guard let processes = Self.ids(Self.system, kAudioHardwarePropertyProcessObjectList) else { return false }
        if processes != clients {
            clients = processes
            mixer = clients.first(where: Self.isMixer)
        }
        return true
    }

    private func activity(on device: AudioObjectID, hasSound: Bool) -> Activity {
        if hasSound && mixer == nil { return (true, false) }
        let own = session?.owner ?? Self.ownProcess()
        var source = hasSound
        var activeMixer = false
        for process in clients where process != own {
            var property = Self.address(kAudioProcessPropertyIsRunningOutput)
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: running))
            guard AudioObjectGetPropertyData(process, &property, 0, nil, &size, &running) == noErr, running != 0,
                  Self.ids(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)?.contains(device) == true
            else { continue }
            if process == mixer {
                activeMixer = true
            } else {
                source = true
            }
            if source && (mixer == nil || activeMixer) { break }
        }
        return (source, activeMixer)
    }

    private static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var property = address(selector)
        property.mScope = scope
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr else { return nil }
        let stride = MemoryLayout<AudioObjectID>.stride
        var values = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        guard !values.isEmpty else { return [] }
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &values) == noErr else { return nil }
        if Int(size) / stride < values.count { values.removeLast(values.count - Int(size) / stride) }
        return values
    }
}
