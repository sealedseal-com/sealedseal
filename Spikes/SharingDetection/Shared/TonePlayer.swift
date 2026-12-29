import AVFoundation
import Observation

/// Plays a quiet generated tone, so that the route can be watched during playback. It starts only with the button.
@MainActor
@Observable
final class TonePlayer {
    private(set) var isPlaying = false
    private(set) var isSessionActive = false
    private var player: AVAudioPlayer?

    /// Returns a text for the log.
    func activateSession() -> String {
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            isSessionActive = true
            return "audio session: playback, active"
        } catch {
            return "audio session: activation failed, \(error.localizedDescription)"
        }
        #else
        return "audio session: does not exist on Mac"
        #endif
    }

    /// Returns a text for the log.
    func play() -> String {
        #if os(iOS)
        let session = activateSession()
        guard isSessionActive else { return session }
        #endif
        do {
            let player = try AVAudioPlayer(data: Self.wave())
            player.numberOfLoops = -1
            guard player.play() else { return "tone: did not start" }
            self.player = player
            isPlaying = true
            return "tone: playing"
        } catch {
            return "tone: failed, \(error.localizedDescription)"
        }
    }

    /// Returns a text for the log.
    func stop() -> String {
        player?.stop()
        player = nil
        isPlaying = false
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            isSessionActive = false
        } catch {
            return "tone: stopped, session deactivation failed, \(error.localizedDescription)"
        }
        #endif
        return "tone: stopped"
    }

    /// One second of a 440 Hz sine as a 16-bit mono WAV, built in memory.
    private static func wave() -> Data {
        let rate = 44_100
        var samples = Data(capacity: rate * 2)
        for i in 0..<rate {
            let value = sin(2 * Double.pi * 440 * Double(i) / Double(rate)) * 0.1
            append(Int16(value * Double(Int16.max)), to: &samples)
        }
        var data = Data("RIFF".utf8)
        append(UInt32(36 + samples.count), to: &data)
        data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16), to: &data)
        append(UInt16(1), to: &data)  // PCM
        append(UInt16(1), to: &data)  // channels
        append(UInt32(rate), to: &data)
        append(UInt32(rate * 2), to: &data)  // bytes per second
        append(UInt16(2), to: &data)  // bytes per frame
        append(UInt16(16), to: &data)  // bits per sample
        data.append(Data("data".utf8))
        append(UInt32(samples.count), to: &data)
        data.append(samples)
        return data
    }

    private static func append(_ value: some FixedWidthInteger, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}
