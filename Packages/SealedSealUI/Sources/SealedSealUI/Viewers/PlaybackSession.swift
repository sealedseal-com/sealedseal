import AVFoundation

/// The audio session of iPhone and iPad during the playback of a video. The Mac has none.
@MainActor
protocol PlaybackSession: AnyObject {
    /// Called when a call, Siri or another app took over the sound.
    var onInterruption: () -> Void { get set }
    /// Makes the sound of a video audible also in silent mode and ends the sound of other apps. When it returns, the
    /// system knows where the sound will go.
    func activate() throws
    /// Lets other apps continue. Call it only after the player has stopped.
    func deactivate()
}

enum PlaybackSessions {
    @MainActor static func system() -> (any PlaybackSession)? {
        #if os(iOS)
        PhonePlaybackSession()
        #else
        nil
        #endif
    }
}

#if os(iOS)
/// Does nothing before the first `activate()`, so that opening a file does not stop music.
private final class PhonePlaybackSession: PlaybackSession {
    /// One for all videos, so that the end of one never comes after the start of the next.
    private static let queue = DispatchQueue(label: "com.sealedseal.playback-session", qos: .userInitiated)

    var onInterruption: () -> Void = {}
    private var observer: (any NSObjectProtocol)?

    func activate() throws {
        if observer == nil { observeInterruptions() }
        try Self.queue.sync {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        }
    }

    /// Not on the main thread, because it can take a while and the cover must appear at once.
    func deactivate() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        Self.queue.async {
            // It also fails when the sound is just ending, but the session is then inactive nevertheless.
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func observeInterruptions() {
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.onInterruption() }
        }
    }
}
#endif
