import AVFoundation
import ChunkedVideoKit
import UniformTypeIdentifiers

/// Plays one sealed video in a muted AVPlayer without a window and measures what a viewer would see.
/// Frames are taken from AVPlayerItemVideoOutput; their bar code proves that the right picture was decoded.
final class Probe {
    let reader: ChunkReader
    let loader: PlayerLoader
    let player = AVPlayer()
    private(set) var item: AVPlayerItem!
    private var output: AVPlayerItemVideoOutput!
    private(set) var frames = 0
    private(set) var wrongFrames = 0
    private(set) var stalls = 0
    private let segmentFrames: Int
    private let abandonsOnSeek: Bool
    /// Play as soon as the first picture is there. Turning off `automaticallyWaitsToMinimizeStalling` instead is not
    /// usable: the player then pauses when it runs out of data and never continues by itself.
    let startsImmediately: Bool
    private var observer: NSObjectProtocol?

    init(store: SealedStore, link: SimulatedLink?, test: Case) {
        segmentFrames = Int(test.segmentSeconds) * Int(TestVideo.framesPerSecond)
        abandonsOnSeek = test.chunksPerRequest != nil
        reader = ChunkReader(store: store, link: link)
        loader = PlayerLoader(reader: reader, fileType: UTType(test.type)!, chunksPerRequest: test.chunksPerRequest)
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        startsImmediately = test.immediate
        observer = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.stalls += 1 }
    }

    /// Starts playback of a new player item from the beginning.
    func open() {
        item = AVPlayerItem(asset: loader.makeAsset())
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        item.add(output)
        player.replaceCurrentItem(with: item)
        player.play()
    }

    struct Timing {
        /// Until the first correct frame, and until a frame 0.1 s later in the video (playback is running).
        var frame: Double?
        var running: Double?
    }

    /// Waits for playback at `target` seconds; gives up after `timeout` or when the item fails.
    func waitForPlayback(at target: Double, since start: Double, timeout: Double = 15) -> Timing {
        var timing = Timing()
        while CACurrentMediaTime() - start < timeout, item.status != .failed {
            spin(0.002)
            guard let time = nextFrameTime(), time > target - 0.04, time < target + 5 else { continue }
            let elapsed = CACurrentMediaTime() - start
            if timing.frame == nil {
                timing.frame = elapsed
                if startsImmediately { player.playImmediately(atRate: 1) }
            }
            if time >= target + 0.1 {
                timing.running = elapsed
                break
            }
        }
        return timing
    }

    func seek(to target: Double, timeout: Double = 15) -> Timing {
        let start = CACurrentMediaTime()
        let time = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        if abandonsOnSeek { loader.abandonOpenRequests() }
        return waitForPlayback(at: target, since: start, timeout: timeout)
    }

    /// Lets the player run and returns by how many seconds playback advanced.
    func play(for seconds: Double) -> Double {
        let before = player.currentTime().seconds
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end {
            spin(0.01)
            _ = nextFrameTime()
        }
        return player.currentTime().seconds - before
    }

    var state: String {
        let names = ["paused", "waiting", "playing"]
        let failure = item.error.map { error in
            let error = error as NSError
            let cause = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { " / \($0.domain) \($0.code)" }
            return ", error \(error.domain) \(error.code)\(cause ?? "")"
        }
        return "item \(item.status == .failed ? "failed" : "ok"), player \(names[player.timeControlStatus.rawValue])"
            + (failure ?? "")
    }

    private func spin(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func nextFrameTime() -> Double? {
        let now = output.itemTime(forHostTime: CACurrentMediaTime())
        var shown = CMTime.invalid
        guard output.hasNewPixelBuffer(forItemTime: now),
            let buffer = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &shown)
        else { return nil }
        // After an exact seek the reported time is the target, so round down to the frame that covers it.
        let expected = Int((shown.seconds * Double(TestVideo.framesPerSecond) + 0.01).rounded(.down)) % segmentFrames
        let found = TestVideo.frameNumber(in: buffer)
        frames += 1
        if found != expected {
            wrongFrames += 1
            print("  wrong frame \(found) instead of \(expected) at \(shown.seconds)")
        }
        return shown.seconds
    }
}

/// Highest memory footprint of this process and the bytes it has written to disk, from the kernel.
func processUsage() -> (peakMegabytes: Double, writtenBytes: UInt64) {
    var info = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return (Double(info.ri_lifetime_max_phys_footprint) / 1_048_576, info.ri_diskio_byteswritten)
}
