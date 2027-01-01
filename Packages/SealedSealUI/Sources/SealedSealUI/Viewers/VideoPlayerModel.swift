import AVFoundation
import AudioToolbox
import Combine
import Observation
import SealedSealCore
import VideoToolbox

/// The loader is made before the model that wants to know about the damage.
@MainActor
private final class DamageReport {
    var onChunk: ((Int) -> Void)?
}

/// Playback of one video. It starts paused.
@MainActor @Observable
final class VideoPlayerModel {
    static let skipSeconds = 10.0
    /// A video on this device is ready sooner, so nothing flashes over it.
    static let loadingDelay = Duration.milliseconds(300)

    private(set) var isReady = false { didSet { updateLoading() } }
    /// Also while the player waits for data.
    private(set) var isPlaying = false {
        didSet {
            controls.isPlaying = isPlaying
            updateLoading()
        }
    }
    /// Whether the video really moves on.
    private(set) var isRunning = false { didSet { updateLoading() } }
    /// Whether to show that the video waits for its content: at the start, after a seek or during playback.
    private(set) var isLoading = true
    @ObservationIgnored private var loadingStart: Task<Void, Never>?
    private(set) var isDamaged = false { didSet { if isDamaged, !oldValue { controls.show() } } }
    /// The player gave up although nothing is wrong with the file, for example because the Mac plays no sound now.
    /// The video stays open at its place and `togglePlayback()` tries again, also when it has never been ready.
    private(set) var isStuck = false {
        didSet {
            if isStuck { controls.show() }
            updateLoading()
        }
    }
    /// Seconds; during a seek already the target.
    private(set) var time = 0.0
    private(set) var duration = 0.0
    var volume: Float = 1 {
        didSet { player.volume = volume }
    }
    /// On iPhone and iPad, where the volume belongs to the system.
    var isMuted = false {
        didSet { player.isMuted = isMuted }
    }
    let controls: FullScreenControls

    @ObservationIgnored let player: AVPlayer
    @ObservationIgnored private let session: (any PlaybackSession)?
    @ObservationIgnored private let isSharing: @MainActor () -> Bool
    /// From the first start until the content is covered or closed.
    @ObservationIgnored private var usesSession = false
    @ObservationIgnored private let loader: VideoLoader
    @ObservationIgnored private let reader: any ContentReader
    @ObservationIgnored private let onFailure: @MainActor (any Error) -> Void
    @ObservationIgnored private let layout: ChunkLayout?
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var itemSubscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var timeObserver: Any?
    /// Until the last of the requested seeks ends.
    private(set) var isSeeking = false { didSet { updateLoading() } }
    @ObservationIgnored private var nextSeek: Double?
    @ObservationIgnored private var playsAfterSeek = false
    @ObservationIgnored private var seekNumber = 0
    /// Stopped before the damaged end; `time` is then the end, although the player may stand well before it.
    @ObservationIgnored private var isAtDamagedEnd = false
    @ObservationIgnored private var damagedChunks: Set<Int> = []
    /// Those whose gap was looked for in the current item.
    @ObservationIgnored private var examinedChunks: Set<Int> = []
    /// Times that cannot be shown because of the damage.
    @ObservationIgnored private(set) var gaps: [Range<Double>] = []
    @ObservationIgnored private var gapObservers: [Any] = []
    @ObservationIgnored private var stall: Task<Void, Never>?
    /// Where playback was started or moved to by the last seek; `nil` when it should not run.
    @ObservationIgnored private var startedAt: Double?
    /// The player takes over a new item only after a while, and until then `currentItem` is another one.
    @ObservationIgnored private var item: AVPlayerItem?
    @ObservationIgnored private let makeItem: @MainActor (AVAsset) -> AVPlayerItem
    /// A click that waits for a possible second one.
    @ObservationIgnored private var click: Task<Void, Never>?
    /// Until the content that the player did not wait for arrives.
    @ObservationIgnored private var lateContent: Task<Void, Never>? { didSet { updateLoading() } }

    /// `onFailure` gets an error of the vault, `ViewerProblem.unreadable` when the content cannot be decoded,
    /// `ViewerProblem.copyProtected`, or `ViewerProblem.notPlayable` when the player refuses the video for another
    /// reason. It may be called more than once. Damage is a failure only when nothing of the video can be played.
    /// `isSharing` is asked right before every start, because the sound may begin to go elsewhere only then. When it
    /// returns `true`, the video does not start; it may already be closed by the lock.
    init(
        reader: any ContentReader, player: AVPlayer = AVPlayer(), session: (any PlaybackSession)? = nil,
        controls: FullScreenControls = FullScreenControls(), isSharing: @escaping @MainActor () -> Bool = { false },
        makeItem: @escaping @MainActor (AVAsset) -> AVPlayerItem = { AVPlayerItem(asset: $0) },
        onFailure: @escaping @MainActor (any Error) -> Void
    ) {
        self.player = player
        self.session = session
        self.controls = controls
        self.isSharing = isSharing
        self.makeItem = makeItem
        self.onFailure = onFailure
        self.reader = reader
        layout = reader.entry.layout
        let damage = DamageReport()
        loader = VideoLoader(
            reader: reader, onDamage: { chunk in DispatchQueue.main.async { damage.onChunk?(chunk) } },
            onFailure: { error in DispatchQueue.main.async { onFailure(error) } })
        // The picture must not go to another device. There is no AirPlay button either.
        player.allowsExternalPlayback = false
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
            MainActor.assumeIsolated {
                self?.isPlaying = status != .paused
                self?.isRunning = status == .playing
                self?.checkGivenUp()
                self?.watchStall()
            }
        }.store(in: &subscriptions)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 4), queue: .main
        ) { [weak self] now in
            MainActor.assumeIsolated {
                // An item opened again starts at zero, but the video continues at its place.
                guard let self, self.isReady, !self.itemHasFailed, !self.isSeeking, !self.isAtDamagedEnd
                else { return }
                self.time = now.seconds
                self.leaveGap()
            }
        }
        damage.onChunk = { [weak self] in self?.chunkIsDamaged($0) }
        // The system pauses the player too, but it could also continue by itself.
        session?.onInterruption = { [weak self] in self?.pause() }
        openItem()
    }

    /// Such an item never plays again and may not even end a seek. Only a new one helps.
    private var itemHasFailed: Bool { item?.status == .failed }

    private func openItem() {
        let item = makeItem(loader.makeAsset())
        itemSubscriptions = []
        // The search in the previous item may have ended without a result.
        examinedChunks = []
        self.item = item
        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
            MainActor.assumeIsolated {
                guard let self, let item else { return }
                if status == .failed { self.itemDidFail(item.error) }
                if status == .readyToPlay { self.itemIsReady(item) }
            }
        }.store(in: &itemSubscriptions)
        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error
                MainActor.assumeIsolated { self?.itemDidFail(error) }
            }
            .store(in: &itemSubscriptions)
        player.replaceCurrentItem(with: item)
        // The player calls such an item ready and then shows nothing.
        Task { [weak self, asset = item.asset] in
            if await Self.isCopyProtected(asset) { self?.onFailure(ViewerProblem.copyProtected) }
        }
    }

    private static func isCopyProtected(_ asset: AVAsset) async -> Bool {
        (try? await asset.load(.hasProtectedContent)) == true
    }

    /// Unless the reason is the protection, which may not be known yet.
    private func report(_ problem: ViewerProblem) {
        guard let asset = item?.asset else { return onFailure(problem) }
        Task { [onFailure] in onFailure(await Self.isCopyProtected(asset) ? ViewerProblem.copyProtected : problem) }
    }

    private func updateLoading() {
        let isWaiting =
            item != nil && (!isReady && !isStuck || isSeeking || isPlaying && !isRunning || lateContent != nil)
        guard isWaiting else {
            loadingStart?.cancel()
            loadingStart = nil
            if isLoading { isLoading = false }
            return
        }
        guard !isLoading, loadingStart == nil else { return }
        loadingStart = Task { [weak self] in
            try? await Task.sleep(for: Self.loadingDelay)
            guard !Task.isCancelled, let self else { return }
            self.loadingStart = nil
            self.isLoading = true
        }
    }

    private func itemIsReady(_ item: AVPlayerItem) {
        duration = item.duration.seconds.isFinite ? item.duration.seconds : 0
        isReady = true
        if !gaps.isEmpty, healthyTime(from: 0) >= duration { return itemDidFail(nil) }
        // Only an item opened again starts elsewhere than at the beginning, or plays at once.
        if time > 0 || playsAfterSeek { seek(to: time) }
        leaveGap()
    }

    /// Stops playback and releases everything the player holds in memory.
    func close() {
        cancelClick()
        loader.close()
        subscriptions = []
        itemSubscriptions = []
        stall?.cancel()
        lateContent?.cancel()
        startedAt = nil
        for observer in gapObservers + [timeObserver].compactMap(\.self) { player.removeTimeObserver(observer) }
        gapObservers = []
        timeObserver = nil
        nextSeek = nil
        playsAfterSeek = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        item = nil
        isReady = false
        isPlaying = false
        isRunning = false
        isStuck = false
        releaseSession()
    }

    /// Stops playback and lets other apps use the sound, when the content is covered.
    func suspend() {
        pause()
        releaseSession()
    }

    private func releaseSession() {
        guard usesSession else { return }
        usesSession = false
        session?.deactivate()
    }

    func pause() {
        cancelClick()
        playsAfterSeek = false
        startedAt = nil
        player.pause()
    }

    /// Starts or pauses when no second click comes. Here, so that everything that stops the video also cancels it: it
    /// must not start under the cover.
    func click(waiting time: Duration) {
        cancelClick()
        click = Task { [weak self] in
            try? await Task.sleep(for: time)
            if !Task.isCancelled { self?.togglePlayback() }
        }
    }

    func cancelClick() {
        click?.cancel()
        click = nil
    }

    func togglePlayback() {
        cancelClick()
        guard isReady || isStuck else { return }
        if isStuck, itemHasFailed {
            if time >= end - 0.1 { seek(to: 0) }
            return openAgain()
        }
        if isPlaying || playsAfterSeek { return pause() }
        if time >= end - 0.1 { seek(to: 0) }
        // A player that is still at the end would stop again at once.
        if isSeeking { playsAfterSeek = true } else { play() }
    }

    private func play() {
        lateContent?.cancel()
        lateContent = nil
        startedAt = nil
        if let session {
            usesSession = true
            do { try session.activate() } catch {
                // For example during a call. It says nothing about the file.
                isStuck = true
                return
            }
        }
        isStuck = false
        guard !isSharing() else { return }
        startedAt = player.currentTime().seconds
        player.play()
    }

    /// The player shows the frame of its time. During a seek it may still show an older one.
    var canTakeFrame: Bool { isReady && !isSeeking }

    /// The frame that is shown right now: upright, at most 512 pixels wide and high, only in memory. `nil` when it cannot
    /// be read.
    func shownFrame() async -> CGImage? {
        guard canTakeFrame, !itemHasFailed else { return nil }
        return await VideoFrame.image(at: player.currentTime(), of: reader)
    }

    func skip(by seconds: Double) { seek(to: time + seconds) }

    /// While one seek runs, only the last of the newer ones is remembered. Otherwise dragging the slider would cancel
    /// every seek before it shows a picture. One that waits for its content from iCloud would only delay the newer one.
    func seek(to seconds: Double) {
        guard isReady || isStuck else { return }
        let target = healthyTime(from: min(max(seconds, 0), duration))
        time = target
        // The player would wait forever for the damaged end.
        isAtDamagedEnd = target >= duration && end < duration
        if isAtDamagedEnd { return pause() }
        // The new item starts there.
        if itemHasFailed { return }
        // Playback that ended or was paused by the system does not go on after the seek.
        if !isSeeking, lateContent == nil, player.timeControlStatus == .paused { startedAt = nil }
        // In a damaged video the running seek may never end.
        guard !isSeeking || isDamaged || isLoading else {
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
                    self.play()
                } else if self.startedAt != nil {
                    self.startedAt = self.player.currentTime().seconds
                    // It may have given up during the seek.
                    self.checkGivenUp()
                }
                self.watchStall()
            }
        }
        loader.endRequests()
    }

    // MARK: Failures

    /// Only a chunk that was refused or content that cannot be decoded is a damage. The user could delete a healthy
    /// file because of a wrong message.
    private func itemDidFail(_ error: (any Error)?) {
        if let error, VideoFailure.isTimeout(error) {
            openAgain()
        } else if let error, VideoFailure.isWithoutSound(error) {
            if itemHasFailed { giveUpItem() } else { giveUp() }
        } else if let chunk = damagedChunks.min() {
            onFailure(VaultError.contentDamaged(chunk: chunk))
        } else if let error, VideoFailure.isUndecodable(error) {
            report(.unreadable)
        } else if itemHasFailed {
            report(.notPlayable)
        } else {
            giveUp()
        }
    }

    /// The player does not always report that it gave up; it may only pause. The system also pauses a running video,
    /// for example during a call, so this holds only for one that has not moved since its start. A failed item reports
    /// its reason itself.
    private func checkGivenUp() {
        let now = player.currentTime().seconds
        guard let startedAt, !isSeeking, !itemHasFailed, player.timeControlStatus == .paused,
            abs(now - startedAt) < 0.01, now < end - 0.1
        else { return }
        giveUp()
    }

    private func giveUp() {
        // The second report of the same.
        guard startedAt != nil, lateContent == nil else { return }
        guard loader.isReading else {
            startedAt = nil
            isStuck = true
            return
        }
        // Not the fault of the player: the content is still on its way from iCloud.
        afterReading { if $0.startedAt != nil { $0.play() } }
    }

    /// As `giveUp()`, but the item has failed, maybe before it was ready or playback started. The next try needs a new
    /// one; it is not made before the user asks for it, because it could fail again and again.
    private func giveUpItem() {
        leaveItem()
        playsAfterSeek = false
        startedAt = nil
        isStuck = true
    }

    /// Continues with a new item at the same place. The player waits only about 18 seconds for the index of the video,
    /// and a slow connection may need more. What has arrived meanwhile is on this device.
    private func openAgain() {
        leaveItem()
        isReady = false
        playsAfterSeek = playsAfterSeek || startedAt != nil || isStuck
        startedAt = nil
        isStuck = false
        // Otherwise the player could start the new item by itself.
        player.pause()
        afterReading { $0.openItem() }
    }

    /// Expects nothing more from the current item: no other report, no end of a seek.
    private func leaveItem() {
        itemSubscriptions = []
        lateContent?.cancel()
        lateContent = nil
        stall?.cancel()
        isSeeking = false
        nextSeek = nil
        seekNumber += 1
    }

    private func afterReading(_ body: @escaping @MainActor (VideoPlayerModel) -> Void) {
        lateContent?.cancel()
        lateContent = Task { [weak self, loader] in
            await loader.finishReading()
            guard !Task.isCancelled, let self else { return }
            self.lateContent = nil
            body(self)
        }
    }

    // MARK: Damage

    private func chunkIsDamaged(_ chunk: Int) {
        damagedChunks.insert(chunk)
        isDamaged = true
        guard let layout, let asset = item?.asset as? AVURLAsset, examinedChunks.insert(chunk).inserted
        else { return }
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
        guard timeObserver != nil, !gaps.contains(gap) else { return }
        gaps.append(gap)
        if isReady, healthyTime(from: 0) >= duration { return itemDidFail(nil) }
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

    /// The player reads ahead, and after a refused chunk it may wait forever, even long before the damaged part or behind
    /// it. Content that is still on its way is no reason to skip anything.
    private func watchStall() {
        stall?.cancel()
        guard !gaps.isEmpty, player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        stall = Task { [weak self] in
            var pause = Duration.seconds(1)
            while true {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled, let self else { return }
                if self.loader.isReading { continue }
                self.leaveStall()
                // Longer each time, because a busy device may only be slow.
                pause *= 2
            }
        }
    }

    func leaveStall() {
        // It may have been paused just now, for example by the cover, and must not start again.
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        let now = time
        // It stops up to about a second before the damaged part.
        if let gap = gaps.first(where: { $0.lowerBound - 2 < now && now < $0.upperBound }) {
            seek(to: gap.upperBound)
        } else if isSeeking {
            seek(to: now)
        } else {
            // What it has is enough to get to the damaged part.
            player.playImmediately(atRate: 1)
        }
    }
}

/// What an error of the player says about the file.
enum VideoFailure {
    private static let undecodable: [AVError.Code] = [
        .fileFormatNotRecognized, .fileFailedToParse, .failedToParse, .decodeFailed, .undecodableMediaData,
    ]

    static func isUndecodable(_ error: any Error) -> Bool {
        guard let code = (error as? AVError)?.code, undecodable.contains(code) else { return false }
        // The decoder of the system, which all apps share, gives up now and then on a busy device.
        return cause(of: error) != kVTVideoDecoderMalfunctionErr
    }

    /// The device plays no sound at the moment, for example a Mac with a closed lid.
    static func isWithoutSound(_ error: any Error) -> Bool { cause(of: error) == kAudioQueueErr_CannotStart }

    private static func cause(of error: any Error) -> OSStatus? {
        let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        return cause?.domain == NSOSStatusErrorDomain ? cause.flatMap { OSStatus(exactly: $0.code) } : nil
    }

    /// The content did not come in time.
    static func isTimeout(_ error: any Error) -> Bool { (error as? URLError)?.code == .timedOut }
}
