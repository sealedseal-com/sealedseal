#if os(macOS)
import AVFoundation
import AudioToolbox

/// A real item that can also turn to `.failed`.
final class FailingItem: AVPlayerItem, @unchecked Sendable {
    private var failure: NSError?

    override var status: Status { failure == nil ? super.status : .failed }
    override var error: (any Error)? { failure ?? super.error }

    func fail(_ error: NSError) {
        willChangeValue(for: \.status)
        failure = error
        didChangeValue(for: \.status)
    }
}

/// A real player that also remembers what it was asked for, so that a test does not have to look at the right moment.
/// Used only on the main thread.
final class RecordingPlayer: AVPlayer, @unchecked Sendable {
    struct Seek {
        let from: Double
        let target: Double
    }

    private(set) var seeks: [Seek] = []
    /// Where playback was started.
    private(set) var starts: [Double] = []
    private(set) var pauses = 0
    /// The times at which the player has to report that it got there.
    private(set) var boundaries: [Double] = []
    private var onTime: (@Sendable (CMTime) -> Void)?
    /// Accepts the start, but the time does not move, as without a working sound output or when the data do not come.
    var hasNoSound = false
    private var isHeld = false
    private var isStalled = false {
        willSet { willChangeValue(for: \.timeControlStatus) }
        didSet { didChangeValue(for: \.timeControlStatus) }
    }

    override var timeControlStatus: TimeControlStatus {
        if isStalled { return .waitingToPlayAtSpecifiedRate }
        return isHeld && !starts.isEmpty && super.timeControlStatus == .paused ? .playing : super.timeControlStatus
    }

    /// Until the next seek or pause the time does not get further, however late the main thread is. The player waits
    /// there, but says that it still plays.
    func hold(at seconds: Double) {
        isHeld = true
        currentItem?.forwardPlaybackEndTime = CMTime(seconds: seconds, preferredTimescale: 600)
    }

    override func play() {
        starts.append(currentTime().seconds)
        guard currentItem?.status != .failed else { return }
        guard !hasNoSound else { return isStalled = true }
        super.play()
    }

    /// As the system after about 15 seconds without sound. It does not always send the notification.
    func giveUp(notifies: Bool = true, cause: OSStatus = kAudioQueueErr_CannotStart) {
        isStalled = false
        guard notifies else { return }
        let cause = NSError(domain: NSOSStatusErrorDomain, code: Int(cause))
        fail(
            NSError(
                domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue, userInfo: [NSUnderlyingErrorKey: cause]
            ))
    }

    /// The item turns to `.failed`, as for good. The time of such an item is zero.
    func failItem(_ error: NSError) {
        (currentItem as? FailingItem)?.fail(error)
        isStalled = false
        onTime?(.zero)
    }

    func fail(_ error: NSError) {
        NotificationCenter.default.post(
            name: AVPlayerItem.failedToPlayToEndTimeNotification, object: currentItem,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: error])
    }

    override func pause() {
        pauses += 1
        // A held player has already stopped, so the system would not report the change.
        let wasHeld = isHeld
        if wasHeld { willChangeValue(for: \.timeControlStatus) }
        super.pause()
        if wasHeld {
            isHeld = false
            currentItem?.forwardPlaybackEndTime = .invalid
            didChangeValue(for: \.timeControlStatus)
        }
        guard isStalled else { return }
        isStalled = false
        // The system reports the time also when playback stops.
        onTime?(currentTime())
    }

    override func seek(
        to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
        completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        seeks.append(Seek(from: currentTime().seconds, target: time.seconds))
        // The end of such a seek is never reported.
        guard currentItem?.status != .failed else { return }
        let goesOn = isHeld && timeControlStatus != .paused
        if isHeld {
            isHeld = false
            currentItem?.forwardPlaybackEndTime = .invalid
        }
        super.seek(
            to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter,
            completionHandler: completionHandler)
        if goesOn { super.play() }
    }

    override func addPeriodicTimeObserver(
        forInterval interval: CMTime, queue: dispatch_queue_t?, using block: @escaping @Sendable (CMTime) -> Void
    ) -> Any {
        onTime = block
        return super.addPeriodicTimeObserver(forInterval: interval, queue: queue, using: block)
    }

    override func addBoundaryTimeObserver(
        forTimes times: [NSValue], queue: dispatch_queue_t?, using block: @escaping @Sendable () -> Void
    ) -> Any {
        boundaries += times.map(\.timeValue.seconds)
        return super.addBoundaryTimeObserver(forTimes: times, queue: queue, using: block)
    }
}
#endif
