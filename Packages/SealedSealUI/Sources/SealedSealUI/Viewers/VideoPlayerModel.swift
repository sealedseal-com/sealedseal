import AVFoundation
import Combine
import Observation
import SealedSealCore

/// Playback of one video. It starts paused.
@MainActor @Observable
final class VideoPlayerModel {
    static let skipSeconds = 10.0

    private(set) var isReady = false
    private(set) var isPlaying = false
    /// Seconds; during a seek already the target.
    private(set) var time = 0.0
    private(set) var duration = 0.0
    var volume: Float = 1 {
        didSet { player.volume = volume }
    }

    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored private let loader: VideoLoader
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var timeObserver: Any?
    /// Until the last of the requested seeks ends.
    @ObservationIgnored private(set) var isSeeking = false
    @ObservationIgnored private var nextSeek: Double?
    @ObservationIgnored private var playsAfterSeek = false

    /// `onFailure` gets an error of the vault, or `ViewerProblem.unreadable` when the player refuses the video.
    /// It may be called more than once.
    init(reader: any ContentReader, onFailure: @escaping @MainActor (any Error) -> Void) {
        loader = VideoLoader(reader: reader) { error in
            DispatchQueue.main.async { onFailure(error) }
        }
        // The picture must not go to another device. There is no AirPlay button either.
        player.allowsExternalPlayback = false
        let item = AVPlayerItem(asset: loader.makeAsset())
        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
            MainActor.assumeIsolated {
                if status == .failed { onFailure(ViewerProblem.unreadable) }
                guard status == .readyToPlay, let self, let seconds = item?.duration.seconds else { return }
                self.duration = seconds.isFinite ? seconds : 0
                self.isReady = true
            }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { onFailure(ViewerProblem.unreadable) } }
            .store(in: &subscriptions)
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
            MainActor.assumeIsolated { self?.isPlaying = status != .paused }
        }.store(in: &subscriptions)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 4), queue: .main
        ) { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, !self.isSeeking else { return }
                self.time = now.seconds
            }
        }
        player.replaceCurrentItem(with: item)
    }

    /// Stops playback and releases everything the player holds in memory.
    func close() {
        loader.close()
        subscriptions = []
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        nextSeek = nil
        playsAfterSeek = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        isReady = false
        isPlaying = false
    }

    func pause() {
        playsAfterSeek = false
        player.pause()
    }

    func togglePlayback() {
        guard isReady else { return }
        if isPlaying || playsAfterSeek { return pause() }
        if time >= duration - 0.1 { seek(to: 0) }
        // A player that is still at the end would stop again at once.
        if isSeeking { playsAfterSeek = true } else { player.play() }
    }

    func skip(by seconds: Double) { seek(to: time + seconds) }

    /// While one seek runs, only the last of the newer ones is remembered. Otherwise dragging the slider would cancel
    /// every seek before it shows a picture.
    func seek(to seconds: Double) {
        guard isReady else { return }
        let target = min(max(seconds, 0), duration)
        time = target
        guard !isSeeking else {
            nextSeek = target
            return
        }
        isSeeking = true
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSeeking = false
                if let next = self.nextSeek {
                    self.nextSeek = nil
                    self.seek(to: next)
                } else if self.playsAfterSeek {
                    self.playsAfterSeek = false
                    self.player.play()
                }
            }
        }
    }
}
