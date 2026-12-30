import CoreAudio
import SwiftUI

struct ListeningMode: Codable, Identifiable {
    let id: Int
    let name: String
    let icon: String

    var symbol: String {
        switch icon {
        case "quiet": "moon.fill"
        case "aware": "ear"
        case "immersion": "person.wave.2.fill"
        case "cinema": "film"
        default: "slider.horizontal.3"
        }
    }
}

struct AudioSettings: Codable {
    var cncLevel: Int
    var spatial: Int
    var windBlock: Bool
    var ancToggle: Bool

    static let spatialValues = ["off", "room", "head"]

    enum CodingKeys: String, CodingKey {
        case cncLevel = "cnc_level", spatial, windBlock = "wind_block", ancToggle = "anc_toggle"
    }
}

struct EQBand: Codable, Identifiable {
    let id: Int
    let name: String
    let minimum: Int
    let maximum: Int
    var value: Int
}

struct Headphones: Codable {
    let model: String
    var name: String?
    var firmware: String?
    var battery: Int?
    var profiles: [ListeningMode]?
    var mode: Int?
    var audio: AudioSettings?
    var anr: String?
    var eq: [EQBand]?
    var sidetone: String?
    var multipoint: Bool?
    var autoPause: Bool?
    var autoAnswer: Bool?
    var prompts: Bool?
    /// Volume levels above silence that the headphones can produce.
    var volumeSteps: Int?
    var canPowerOff: Bool?
    var unavailable: [String]

    var title: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? model }

    /// The state the headphones will have once `change` is applied.
    func applying(_ change: Change) -> Headphones {
        var copy = self
        switch (change.control, change.value) {
        case ("mode", .number(let value)): copy.mode = value
        case ("anr", .text(let value)): copy.anr = value
        case ("noise", .number(let value)): copy.audio?.cncLevel = value
        case ("spatial", .text(let value)):
            copy.audio?.spatial = AudioSettings.spatialValues.firstIndex(of: value) ?? 0
        case ("wind", .toggle(let value)): copy.audio?.windBlock = value
        case ("anc", .toggle(let value)): copy.audio?.ancToggle = value
        case ("eq", .bands(let values)):
            for (index, value) in values.enumerated() { copy.eq?[index].value = value }
        case ("sidetone", .text(let value)): copy.sidetone = value
        case ("multipoint", .toggle(let value)): copy.multipoint = value
        case ("autoPause", .toggle(let value)): copy.autoPause = value
        case ("autoAnswer", .toggle(let value)): copy.autoAnswer = value
        case ("prompts", .toggle(let value)): copy.prompts = value
        default: break
        }
        return copy
    }

    static let demo = Headphones(
        model: "Bose QC Ultra Headphones 2", name: "QC Ultra Headphones",
        firmware: "8.2.20", battery: 78,
        profiles: [
            .init(id: 0, name: "Quiet", icon: "quiet"),
            .init(id: 1, name: "Aware", icon: "aware"),
            .init(id: 2, name: "Immersion", icon: "immersion"),
            .init(id: 3, name: "Cinema", icon: "cinema"),
        ], mode: 0, audio: .init(cncLevel: 2, spatial: 0, windBlock: false, ancToggle: true),
        eq: [
            .init(id: 0, name: "Bass", minimum: -10, maximum: 10, value: 3),
            .init(id: 1, name: "Mid", minimum: -10, maximum: 10, value: 0),
            .init(id: 2, name: "Treble", minimum: -10, maximum: 10, value: 2),
        ], sidetone: "low", multipoint: true, autoPause: true, autoAnswer: false,
        prompts: true, unavailable: []
    )
}

enum SettingValue: Encodable, Sendable {
    case number(Int), text(String), toggle(Bool), bands([Int])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value): try container.encode(value)
        case .text(let value): try container.encode(value)
        case .toggle(let value): try container.encode(value)
        case .bands(let values): try container.encode(values)
        }
    }
}

struct Change: Sendable {
    let control: String
    let value: SettingValue
}

private struct BridgeRequest: Encodable, Sendable {
    var control: String?
    var value: SettingValue?
    var quick: Bool?
    var among: [String]?
}

private struct BridgeReply: Decodable, Sendable {
    var snapshot: Headphones?
    var address: String?
    var warning: String?
    var error: String?
    var notFound: Bool?
    var retry: Bool?
    var powerSent: Bool?
}

private struct BridgeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Talks to bridge.py, which stays running so each change costs one Bluetooth round trip.
private final class Bridge: @unchecked Sendable {
    // All mutable state is confined to this queue.
    private let queue = DispatchQueue(label: "org.bosectl.bridge", qos: .userInitiated)
    private var process: Process?
    private var input = Pipe()
    private var output = Pipe()

    init() {
        signal(SIGPIPE, SIG_IGN)  // Report a helper that has exited as an error instead of quitting.
    }

    func send(_ request: BridgeRequest) async throws -> BridgeReply {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.exchange(request) }) }
        }
    }

    private func exchange(_ request: BridgeRequest) throws -> BridgeReply {
        let process = try runningProcess()
        // A failed OS-level Bluetooth call can outlive the backend's own timeouts.
        let timeout = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timeout)
        defer { timeout.cancel() }

        do {
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request) + [0x0A])
            var line = Data()
            while line.last != 0x0A {
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { throw CocoaError(.fileReadUnknown) }
                line += chunk
            }
            let reply = try JSONDecoder().decode(BridgeReply.self, from: line)
            if reply.retry == true {
                // macOS can report a failure and then open the channel anyway. Nothing holds
                // that channel, so it blocks every later attempt until the helper exits.
                process.terminate()
                self.process = nil
            }
            return reply
        } catch {
            process.terminate()
            self.process = nil
            throw BridgeError(message: "The Bluetooth helper stopped. Check that Bose Control is allowed in "
                              + "System Settings → Privacy & Security → Bluetooth.")
        }
    }

    private func runningProcess() throws -> Process {
        if let process, process.isRunning { return process }
        guard let python = Bundle.main.object(forInfoDictionaryKey: "BoseControlPython") as? String,
              FileManager.default.isExecutableFile(atPath: python),
              let script = Bundle.main.url(forResource: "bridge", withExtension: "py") else {
            throw BridgeError(message: "The Python environment is missing. Rebuild Bose Control from the repository.")
        }
        let process = Process()
        input = Pipe()
        output = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-B", "-E", script.path]
        process.standardInput = input  // Closes when the app quits, which ends the helper.
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        return process
    }
}

/// Watches which Bluetooth audio devices are connected to this Mac.
/// IOBluetoothDevice.isConnected() is not reliable on recent macOS versions.
private enum BluetoothAudio {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Bluetooth addresses, formatted like "00-11-22-33-44-55".
    static func connected() -> Set<String> {
        var property = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &property, 0, nil, &size, &devices) == noErr else { return [] }
        devices = Array(devices.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))

        return Set(devices.compactMap { device in
            var transport: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var property = address(kAudioDevicePropertyTransportType)
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &transport) == noErr,
                  [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(transport)
            else { return nil }
            var uid: Unmanaged<CFString>?
            size = UInt32(MemoryLayout.size(ofValue: uid))
            property = address(kAudioDevicePropertyDeviceUID)
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &uid) == noErr else { return nil }
            // The UID is the address followed by ":input" or ":output".
            return (uid?.takeRetainedValue() as String?)?.prefix { $0 != ":" }.lowercased()
        })
    }

    static func onChange(_ handler: @escaping @MainActor () -> Void) {
        var property = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(system, &property, .main) { _, _ in
            MainActor.assumeIsolated(handler)
        }
    }
}

@MainActor
final class HeadphoneStore: ObservableObject {
    static let shared = HeadphoneStore(demo: CommandLine.arguments.contains("--demo"))

    /// What the controls show: the last state read, plus changes still on their way.
    @Published private(set) var headphones: Headphones?
    @Published private(set) var isConnecting = false
    @Published private(set) var message: String?
    let demo: Bool

    /// `connect` may reach for paired headphones that aren’t connected to this Mac;
    /// the others only talk to devices that already are.
    private enum Refresh { case quick, full, connect }

    private let bridge = Bridge()
    private var confirmed: Headphones?
    private var pending: [Change] = []
    private var pendingRefresh: Refresh?
    private var isRunning = false
    private var waitingLink: (url: URL, expires: Date)?
    /// Formatted like `VolumeControl.outputAddress`.
    private(set) var address: String?
    private var connected: Set<String> = []

    init(demo: Bool) {
        self.demo = demo
        if demo {
            headphones = .demo
            return
        }
        connected = BluetoothAudio.connected()
        if !connected.isEmpty { detect() }
        BluetoothAudio.onChange { [weak self] in self?.devicesChanged() }
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                self.refreshQuietly()
            }
        }
    }

    /// Whether the Mac’s sound is playing on these headphones.
    func isOutput(of volume: VolumeControl) -> Bool { headphones != nil && address == volume.outputAddress }

    /// Reads everything, connecting to the headphones if needed.
    func refresh() {
        guard !demo else { return }
        pendingRefresh = .connect
        run()
    }

    /// Looks for supported headphones among the connected devices.
    private func detect() {
        if pendingRefresh != .connect { pendingRefresh = .full }
        run()
    }

    /// Picks up battery level and changes made on the headphones, without
    /// pulling them back if they have left for another device.
    func refreshQuietly() {
        guard !demo, pendingRefresh == nil, confirmed != nil,
              let address, connected.contains(address) else { return }
        pendingRefresh = .quick
        run()
    }

    func update(_ control: String, _ value: SettingValue) {
        guard let current = headphones else { return }
        let change = Change(control: control, value: value)
        headphones = current.applying(change)
        guard !demo else { return }
        // Only the latest value matters while a slider is moving.
        if let last = pending.last, last.control == control { pending.removeLast() }
        pending.append(change)
        run()
    }

    func powerOff() {
        if headphones?.canPowerOff == true { update("power", .toggle(false)) }
    }

    /// Handles bosecontrol://mode/<name> and bosecontrol://noise-cancellation/toggle.
    /// Any app or website can open these, so they must stay harmless: no volume, power or settings.
    func open(_ url: URL) {
        guard let headphones else {
            // The link may have launched the app, so give the headphones time to connect.
            waitingLink = (url, Date(timeIntervalSinceNow: 10))
            return
        }
        let name = url.lastPathComponent.lowercased()
        switch url.host()?.lowercased() {
        case "mode":
            if let mode = headphones.profiles?.first(where: { $0.name.lowercased() == name }), mode.id != headphones.mode {
                update("mode", .number(mode.id))
            }
        case "noise-cancellation" where name == "toggle":
            if let audio = headphones.audio { update("anc", .toggle(!audio.ancToggle)) }
        default: break
        }
    }

    private func openWaitingLink() {
        guard let link = waitingLink, headphones != nil else { return }
        waitingLink = nil
        if link.expires > Date() { open(link.url) }
    }

    private func devicesChanged() {
        let previous = connected
        connected = BluetoothAudio.connected()
        if let address, previous.contains(address), !connected.contains(address) {
            disconnect(message: nil)
        } else if confirmed == nil, !connected.subtracting(previous).isEmpty {
            // Opening the control channel while macOS is still connecting often fails.
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if confirmed == nil, !connected.isEmpty { detect() }
            }
        }
    }

    /// Repeats a request whose connection failed, as long as the headphones are still here.
    private func send(_ request: BridgeRequest) async throws -> BridgeReply {
        var reply = try await bridge.send(request)
        for delay in [1, 3] {
            guard reply.retry == true else { break }
            try await Task.sleep(for: .seconds(delay))
            if let among = request.among, connected.isDisjoint(with: among) { break }
            reply = try await bridge.send(request)
        }
        return reply
    }

    private func disconnect(message: String?) {
        confirmed = nil
        headphones = nil
        address = nil
        pending = []
        self.message = message
    }

    /// Sends queued work one request at a time, changes first.
    private func run() {
        guard !isRunning else { return }
        isRunning = true
        Task {
            while let request = nextRequest() {
                isConnecting = confirmed == nil
                do {
                    let reply = try await send(request)
                    if reply.notFound == true, request.among != nil {
                        disconnect(message: nil)  // Other audio devices are not a problem to report.
                        continue
                    }
                    // The controls go away once macOS reports that the headphones have disconnected.
                    if reply.powerSent == true { continue }
                    guard let snapshot = reply.snapshot else {
                        throw BridgeError(message: reply.error ?? "The headphones returned no status.")
                    }
                    confirmed = snapshot
                    address = reply.address?.lowercased().replacingOccurrences(of: ":", with: "-")
                    headphones = pending.reduce(snapshot) { $0.applying($1) }
                    if request.quick == nil || reply.warning != nil { message = reply.warning }
                    openWaitingLink()
                } catch {
                    disconnect(message: error.localizedDescription)
                }
            }
            isConnecting = false
            isRunning = false
        }
    }

    private func nextRequest() -> BridgeRequest? {
        if !pending.isEmpty {
            let change = pending.removeFirst()
            return .init(control: change.control, value: change.value, among: address.map { [$0] })
        }
        guard let refresh = pendingRefresh else { return nil }
        pendingRefresh = nil
        return .init(quick: refresh == .quick ? true : nil, among: refresh == .connect ? nil : Array(connected))
    }
}
