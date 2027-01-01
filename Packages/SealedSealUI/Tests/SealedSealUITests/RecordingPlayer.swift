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
    /// Accepts the start, but waits for more data than it gets, until it has to start at once.
    var waitsForMore = false
    private(set) var immediateStarts = 0
    private var heldAt: CMTime?
    private var isStalled = false {
        willSet { willChangeValue(for: \.timeControlStatus) }
        didSet { didChangeValue(for: \.timeControlStatus) }
    }

    override var timeControlStatus: TimeControlStatus {
        isStalled ? .waitingToPlayAtSpecifiedRate : super.timeControlStatus
    }

    /// Until the next seek or pause the time does not get further, however late the main thread is, and the player still
    /// plays. The system must not stop it there: its pause could come only after a seek from that place, and would stop
    /// the playback behind it. Without that pause the time of the system goes on, so the player hides it.
    func hold(at seconds: Double) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        heldAt = time
        actionAtItemEnd = .none
        currentItem?.forwardPlaybackEndTime = time
    }

    /// `actionAtItemEnd` stays, because its change would stop at once a player that is behind the end.
    private func release() {
        guard heldAt != nil else { return }
        heldAt = nil
        currentItem?.forwardPlaybackEndTime = .invalid
    }

    private func limited(_ time: CMTime) -> CMTime { heldAt.map { min(time, $0) } ?? time }

    override func currentTime() -> CMTime { limited(super.currentTime()) }

    override func play() {
        starts.append(currentTime().seconds)
        guard currentItem?.status != .failed else { return }
        guard !hasNoSound, !waitsForMore else { return isStalled = true }
        super.play()
    }

    override func playImmediately(atRate rate: Float) {
        immediateStarts += 1
        guard !hasNoSound else { return }
        isStalled = false
        super.playImmediately(atRate: rate)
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
        super.pause()
        release()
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
        release()
        super.seek(
            to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter,
            completionHandler: completionHandler)
    }

    override func addPeriodicTimeObserver(
        forInterval interval: CMTime, queue: dispatch_queue_t?, using block: @escaping @Sendable (CMTime) -> Void
    ) -> Any {
        onTime = block
        return super.addPeriodicTimeObserver(forInterval: interval, queue: queue) { [weak self] time in
            block(self?.limited(time) ?? time)
        }
    }

    override func addBoundaryTimeObserver(
        forTimes times: [NSValue], queue: dispatch_queue_t?, using block: @escaping @Sendable () -> Void
    ) -> Any {
        boundaries += times.map(\.timeValue.seconds)
        return super.addBoundaryTimeObserver(forTimes: times, queue: queue, using: block)
    }
}
#endif
