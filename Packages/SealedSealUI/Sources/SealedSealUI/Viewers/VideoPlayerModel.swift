import AVFoundation
import Combine
import Observation
import SealedSealCore

/// The loader is made before the model that wants to know about the damage.
@MainActor
private final class DamageReport {
    var onChunk: ((Int) -> Void)?
}

/// Playback of one video. It starts paused.
@MainActor @Observable
final class VideoPlayerModel {
    static let skipSeconds = 10.0

    private(set) var isReady = false
    /// Also while the player waits for data.
    private(set) var isPlaying = false
    /// Whether the video really moves on.
    private(set) var isRunning = false
    private(set) var isDamaged = false
    /// Seconds; during a seek already the target.
    private(set) var time = 0.0
    private(set) var duration = 0.0
    var volume: Float = 1 {
        didSet { player.volume = volume }
    }

    @ObservationIgnored let player: AVPlayer
    @ObservationIgnored private let loader: VideoLoader
    @ObservationIgnored private let onFailure: @MainActor (any Error) -> Void
    @ObservationIgnored private let layout: ChunkLayout?
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var timeObserver: Any?
    /// Until the last of the requested seeks ends.
    @ObservationIgnored private(set) var isSeeking = false
    @ObservationIgnored private var nextSeek: Double?
    @ObservationIgnored private var playsAfterSeek = false
    @ObservationIgnored private var seekNumber = 0
    /// Stopped before the damaged end; `time` is then the end, although the player may stand well before it.
    @ObservationIgnored private var isAtDamagedEnd = false
    @ObservationIgnored private var damagedChunks: Set<Int> = []
    /// Times that cannot be shown because of the damage.
    @ObservationIgnored private(set) var gaps: [Range<Double>] = []
    @ObservationIgnored private var gapObservers: [Any] = []
    @ObservationIgnored private var stall: Task<Void, Never>?

    /// `onFailure` gets an error of the vault, or `ViewerProblem.unreadable` when the player refuses the video.
    /// It may be called more than once. Damage is a failure only when nothing of the video can be played.
    init(
        reader: any ContentReader, player: AVPlayer = AVPlayer(), onFailure: @escaping @MainActor (any Error) -> Void
    ) {
        self.player = player
        self.onFailure = onFailure
        layout = reader.entry.layout
        let damage = DamageReport()
        loader = VideoLoader(
            reader: reader, onDamage: { chunk in DispatchQueue.main.async { damage.onChunk?(chunk) } },
            onFailure: { error in DispatchQueue.main.async { onFailure(error) } })
        // The picture must not go to another device. There is no AirPlay button either.
        player.allowsExternalPlayback = false
        let item = AVPlayerItem(asset: loader.makeAsset())
        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
            MainActor.assumeIsolated {
                if status == .failed { self?.itemDidFail() }
                guard status == .readyToPlay, let self, let seconds = item?.duration.seconds else { return }
                self.duration = seconds.isFinite ? seconds : 0
                self.isReady = true
                if !self.gaps.isEmpty, self.healthyTime(from: 0) >= self.duration { return self.itemDidFail() }
                self.leaveGap()
            }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.itemDidFail() } }
            .store(in: &subscriptions)
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
            MainActor.assumeIsolated {
                self?.isPlaying = status != .paused
                self?.isRunning = status == .playing
                self?.watchStall()
            }
        }.store(in: &subscriptions)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 4), queue: .main
        ) { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, !self.isSeeking, !self.isAtDamagedEnd else { return }
                self.time = now.seconds
                self.leaveGap()
            }
        }
        player.replaceCurrentItem(with: item)
        damage.onChunk = { [weak self] in self?.chunkIsDamaged($0) }
    }

    /// Stops playback and releases everything the player holds in memory.
    func close() {
        loader.close()
        subscriptions = []
        stall?.cancel()
        for observer in gapObservers + [timeObserver].compactMap(\.self) { player.removeTimeObserver(observer) }
        gapObservers = []
        timeObserver = nil
        nextSeek = nil
        playsAfterSeek = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        isReady = false
        isPlaying = false
        isRunning = false
    }

    func pause() {
        playsAfterSeek = false
        player.pause()
    }

    func togglePlayback() {
        guard isReady else { return }
        if isPlaying || playsAfterSeek { return pause() }
        if time >= end - 0.1 { seek(to: 0) }
        // A player that is still at the end would stop again at once.
        if isSeeking { playsAfterSeek = true } else { player.play() }
    }

    func skip(by seconds: Double) { seek(to: time + seconds) }

    /// While one seek runs, only the last of the newer ones is remembered. Otherwise dragging the slider would cancel
    /// every seek before it shows a picture.
    func seek(to seconds: Double) {
        guard isReady else { return }
        let target = healthyTime(from: min(max(seconds, 0), duration))
        time = target
        // The player would wait forever for the damaged end.
        isAtDamagedEnd = target >= duration && end < duration
        if isAtDamagedEnd { return pause() }
        // In a damaged video the running seek may never end.
        guard !isSeeking || isDamaged else {
            nextSeek = target
            return
        }
        isSeeking = true
        nextSeek = nil
        seekNumber += 1
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero
        ) { [weak self, seekNumber] _ in
            DispatchQueue.main.async {
                guard let self, seekNumber == self.seekNumber else { return }
                self.isSeeking = false
                if let next = self.nextSeek {
                    self.nextSeek = nil
                    self.seek(to: next)
                } else if self.playsAfterSeek {
                    self.playsAfterSeek = false
                    self.player.play()
                }
                self.watchStall()
            }
        }
    }

    // MARK: Damage

    private func itemDidFail() {
        if let chunk = damagedChunks.min() {
            onFailure(VaultError.contentDamaged(chunk: chunk))
        } else {
            onFailure(ViewerProblem.unreadable)
        }
    }

    private func chunkIsDamaged(_ chunk: Int) {
        guard let layout, let asset = player.currentItem?.asset as? AVURLAsset, damagedChunks.insert(chunk).inserted
        else { return }
        isDamaged = true
        Task { [weak self] in
            // Does not finish before the player has the index of the video.
            if let gap = await VideoDamage.gap(from: layout.plaintextRange(ofChunk: chunk), in: asset) {
                self?.add(gap)
            }
        }
    }

    /// The first time from `time` on that can be shown; `duration` when there is none.
    private func healthyTime(from time: Double) -> Double {
        var time = time
        while let gap = gaps.first(where: { $0.contains(time) }) { time = gap.upperBound }
        return min(time, duration)
    }

    /// Where playback ends: before the damage that reaches to the end of the video.
    private var end: Double {
        gaps.map(\.lowerBound).filter { healthyTime(from: $0) >= duration }.min() ?? duration
    }

    private func add(_ gap: Range<Double>) {
        guard timeObserver != nil else { return }
        gaps.append(gap)
        if isReady, healthyTime(from: 0) >= duration { return itemDidFail() }
        // The periodic observer alone would come late.
        let start = NSValue(time: CMTime(seconds: gap.lowerBound, preferredTimescale: 600))
        gapObservers.append(
            player.addBoundaryTimeObserver(forTimes: [start], queue: .main) { [weak self] in
                MainActor.assumeIsolated {
                    // The periodic observer may not know the time yet.
                    if let self, self.isRunning, !self.isSeeking { self.seek(to: gap.upperBound) }
                }
            })
        leaveGap()
        watchStall()
    }

    /// Moves on behind a damaged part.
    private func leaveGap() {
        guard isReady, let gap = gaps.first(where: { $0.contains(time) }) else { return }
        seek(to: gap.upperBound)
    }

    /// The player may stop up to about a second before the damaged part, because it reads ahead, and waits forever.
    private func watchStall() {
        stall?.cancel()
        guard !gaps.isEmpty, player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        stall = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            let now = self.time
            if let gap = self.gaps.first(where: { $0.lowerBound - 2 < now && now < $0.upperBound }) {
                self.seek(to: gap.upperBound)
            }
        }
    }
}
