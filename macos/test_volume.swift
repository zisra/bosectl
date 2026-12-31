import CoreAudio
import Foundation

/// Runs without a Bluetooth connection or permission to capture audio.
@main
struct VolumeTests {
    @MainActor static func main() {
        guard #available(macOS 14.4, *) else { return }
        typealias Route = SoftwareVolume.Route
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition {
                failures += 1
                print("FAIL: \(message)")
            }
        }

        let other = "__other_audio__"
        check(MixerCompatibility.blocksFineSteps(menuBar: true, volumes: [other: 0], hidden: [:]),
              "A muted system group must leave original playback in place.")
        check(!MixerCompatibility.blocksFineSteps(menuBar: true, volumes: [other: 1], hidden: [:]),
              "An unmuted group lets finer steps play.")
        check(!MixerCompatibility.blocksFineSteps(menuBar: true, volumes: [other: 0], hidden: [other: "Other"]),
              "A group hidden from the mixer has no audio tap.")
        check(!MixerCompatibility.blocksFineSteps(menuBar: false, volumes: [other: 0], hidden: [:]),
              "A Dock app has its own mixer row.")
        check(!MixerCompatibility.blocksFineSteps(menuBar: true, volumes: [:], hidden: [:]),
              "Missing mixer settings leave fine steps enabled.")

        let quiet = VolumeControl.gain(volume: 0.01, steps: 31)
        let menu = (0...100).map { Float($0) / 100 }
        let keys = (0...16).map { Float($0) / 16 }
        let gains = (menu + keys).map { VolumeControl.gain(volume: $0, steps: 31) }
        check(gains.allSatisfy { $0 > 0 && $0 <= 1 }, "Fine steps must never silence or amplify playback.")
        check(gains.contains(1) && gains.contains { $0 < 1 }, "Sweep crosses full-gain and quieter levels.")
        for mixer in [false, true] {
            let expected: Route = mixer ? .shared : .fine
            check(gains.allSatisfy { Route.select(gain: $0, mixerActive: mixer, hasSource: true) == expected },
                  "Native and menu steps must use one playback route throughout the sweep.")
        }
        check(VolumeControl.gain(volume: 0.21999997, steps: 31) == 1,
              "Bluetooth readback at 22% must match the slider's full-gain stop.")
        check(Route.select(gain: nil, mixerActive: true, hasSource: true) == .direct,
              "Turning the feature off always clears the mixer warning.")
        check(Route.select(gain: quiet, mixerActive: true, hasSource: false) == .mixer,
              "Let a mixer playing alone keep its output.")
        check(Route.exclusions(own: 147, mixer: 148) == [147, 148],
              "Do not capture our output or the downstream mix.")
        check(Route.exclusions(own: 147, mixer: nil) == [147],
              "Always exclude our own playback when the mixer exits.")
        for order in [[true, false], [false, true]] {
            let routes = order.map { Route.select(gain: quiet, mixerActive: $0, hasSource: true) }
            check(routes == (order[0] ? [.shared, .fine] : [.fine, .shared]),
                  "Both startup orders process the source without capturing Vorssaint.")
        }
        check(VolumeControl.limited(92, maximum: 45, isHeadphone: true) == 45,
              "The headphone limit applies to a typed volume.")
        check(VolumeControl.limited(92, maximum: 45, isHeadphone: false) == 92,
              "The headphone limit leaves other outputs alone.")
        check(VolumeControl.limited(0, maximum: 45, isHeadphone: true) == 0,
              "A volume limit never increases the volume.")

        let supported = AudioValueRange(mMinimum: 14, mMaximum: 1024)
        check(SoftwareVolume.preferredFrames(current: 512, range: supported) == 64,
              "Reduce the default buffer on the Bose output.")
        check(SoftwareVolume.preferredFrames(current: 32, range: supported) == 32,
              "Never increase the current buffer.")
        check(SoftwareVolume.preferredFrames(current: 512, range: .init(mMinimum: 512, mMaximum: 1024)) == 512,
              "Respect the device minimum.")
        check(SoftwareVolume.preferredFrames(current: 512, range: .init(mMinimum: 96, mMaximum: 512)) == 128,
              "Use 128 frames on devices that refuse 64.")
        check(SoftwareVolume.preferredFrames(current: 512, range: .init(mMinimum: 200, mMaximum: 512)) == 256,
              "Keep the 256-frame fallback.")
        let input = [Float](repeating: 1, count: 512)
        var samples = [Float](repeating: 0, count: 512)
        SoftwareVolume.applyGain(input, to: &samples, frames: 256, sourceChannels: 2, channels: 2,
                                 from: 1, to: 0.5)
        check(samples[0] < 1 && samples[0] > 0.95 && samples[0] == samples[1],
              "Both channels start with the same smooth gain ramp.")
        check(samples[94...].allSatisfy { $0 == 0.5 },
              "A gain change settles within 48 frames even with a 256-frame Bluetooth buffer.")
        SoftwareVolume.applyGain(input, to: &samples, frames: 12, sourceChannels: 1, channels: 2,
                                 from: 0.5, to: 1)
        check(samples[22] == 1 && samples[23] == 1 && samples[24] < 1,
              "A short mono buffer ramps within bounds and feeds both channels.")
        let stereo = (0..<512).map { Float($0 - 256) / 256 }
        SoftwareVolume.applyGain(stereo, to: &samples, frames: 256, sourceChannels: 2, channels: 2,
                                 from: 0.5, to: 1)
        check(samples[94...] == stereo[94...], "Both channels pass through unchanged after ramping to unity.")
        SoftwareVolume.applyGain(stereo, to: &samples, frames: 256, sourceChannels: 2, channels: 2,
                                 from: 1, to: 1)
        check(samples == stereo, "Unity playback copies every sample exactly.")
        if failures > 0 { exit(1) }
        print("Volume tests passed.")
    }
}
