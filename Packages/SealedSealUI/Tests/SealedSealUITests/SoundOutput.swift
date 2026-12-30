#if os(macOS)
import CoreAudio
import Foundation
import Synchronization
import Testing

/// Whether the Mac plays sound. With a closed lid, when something keeps the system awake, the output device starts but
/// never asks for data. `AVPlayer` takes the time from it, so a video with sound then stands still, even a muted one.
enum SoundOutput {
    /// `false` only when the device started and did nothing. Every other problem has to show in the tests.
    private static let isRunning = Task { try await checkIsRunning() }

    static func canPlayVideo() async throws -> Bool {
        // Nothing may be skipped there.
        if ProcessInfo.processInfo.environment["CI"] != nil { return true }
        return try await isRunning.value
    }

    /// Plays nothing: the buffers are silent when they come and stay so.
    private static func checkIsRunning() async throws -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let system = AudioObjectID(kAudioObjectSystemObject)
        // Without a device the player has another clock.
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device) == noErr,
            device != kAudioObjectUnknown
        else { return true }

        let requests = RequestCount()
        var callback: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&callback, device, nil) { _, _, _, _, _ in requests.add() }
        guard status == noErr, let callback else { return true }
        defer { AudioDeviceDestroyIOProcID(device, callback) }
        guard AudioDeviceStart(device, callback) == noErr else { return true }
        defer { AudioDeviceStop(device, callback) }
        // A running device asks within milliseconds, a wireless one may need a while to connect.
        let end = ContinuousClock.now + .seconds(5)
        while requests.isZero {
            guard ContinuousClock.now < end else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private final class RequestCount: Sendable {
        private let count = Atomic(0)
        var isZero: Bool { count.load(ordering: .relaxed) == 0 }
        func add() { count.add(1, ordering: .relaxed) }
    }
}

extension Trait where Self == ConditionTrait {
    /// For tests that wait until the time of a video moves on.
    static var playsVideo: Self {
        .enabled("The sound output does not run, as with a closed lid, so a video with sound stands still.") {
            try await SoundOutput.canPlayVideo()
        }
    }
}
#endif
