#if os(macOS)
import AVFoundation
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import Testing
import VideoToolbox

@testable import SealedSealUI

/// Plays without a window; the sound of the made-up video is silence.
@MainActor @Suite(.serialized) struct VideoViewerTests {
    private static let chunkSize = 1 << 20
    static let video = Task { try await makeVideo() }

    /// 10 seconds in 720p with the index at the end of the file. Without `draw` it is noise of about 20 MB.
    static func makeVideo(
        hasSound: Bool = true, type: AVFileType = .mov, transform: CGAffineTransform = .identity,
        draw: ((_ context: CGContext, _ size: CGSize, _ frame: Int) -> Void)? = nil
    ) async throws -> Data {
        let url = FileManager.default.testDirectory.appending(path: "\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let (width, height, frames) = (1280, 720, 100)
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 16_000_000, AVVideoMaxKeyFrameIntervalKey: 10,
                ],
            ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        let sound = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
        if hasSound { writer.add(sound) }
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var soundCount = hasSound ? 0 : frames
        // At most a second ahead, so that sound and picture of the same time are close together in the file.
        func addSound(upTo frame: Int) throws {
            while soundCount < min(frame + 10, frames), sound.isReadyForMoreMediaData {
                sound.append(try silence(from: soundCount * 4410, count: 4410))
                soundCount += 1
            }
            if soundCount == frames { sound.markAsFinished() }
        }
        for frame in 0..<frames {
            if soundCount < frames { try addSound(upTo: frame) }
            while !input.isReadyForMoreMediaData {
                if soundCount < frames { try addSound(upTo: frame) }
                try await Task.sleep(for: .milliseconds(5))
            }
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
            let buffer = try #require(created)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let draw {
                let context = try #require(
                    CGContext(
                        data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
                draw(context, CGSize(width: width, height: height), frame)
            } else {
                arc4random_buf(CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetDataSize(buffer))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10))
        }
        input.markAsFinished()
        while soundCount < frames {
            try addSound(upTo: frames)
            try await Task.sleep(for: .milliseconds(5))
        }
        await writer.finishWriting()
        return try Data(contentsOf: url)
    }

    private static func silence(from start: Int, count: Int) throws -> CMSampleBuffer {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true))
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: count * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let data = try #require(block)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: data, offsetIntoDestination: 0, dataLength: count * 2)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: data, formatDescription: format.formatDescription, sampleCount: count,
            presentationTimeStamp: CMTime(value: Int64(start), timescale: 44_100), packetDescriptions: nil,
            sampleBufferOut: &sample)
        return try #require(sample)
    }

    private final class Calls { var locked = 0 }
    private let calls = Calls()

    private struct Opened {
        let vault: InMemoryVaultService
        let entry: CatalogEntry
        let model: ViewerModel
    }

    private func openVideo(_ content: Data, chunkSize: Int = chunkSize) async throws -> Opened {
        let vault = InMemoryVaultService(password: "a", chunkSize: chunkSize)
        try await vault.unlock(password: "a")
        let entry = try await vault.addFile(named: "a.mov", content: content)
        let model = ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {},
            onLocked: { [calls] in calls.locked += 1 })
        return Opened(vault: vault, entry: entry, model: model)
    }

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        // The limit only ends a test that would wait forever.
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    private func problem(_ model: ViewerModel) -> ViewerProblem? {
        if case .failed(let problem) = model.content { problem } else { nil }
    }

    private nonisolated static func pixels(of asset: AVAsset, at seconds: Double) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let end = ContinuousClock.now + .seconds(60)
        while true {
            do {
                let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
                return try #require(image.dataProvider?.data) as Data
            } catch  where isDecoderMalfunction(error) && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The decoder of the system, which all processes share, gives up now and then on a busy computer. Damaged data
    /// have another code.
    private nonisolated static func isDecoderMalfunction(_ error: any Error) -> Bool {
        let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        return cause?.domain == NSOSStatusErrorDomain && cause?.code == Int(kVTVideoDecoderMalfunctionErr)
    }

    @Test func loaderGivesTheSamePicturesAsTheFile() async throws {
        let content = try await Self.video.value
        #expect(content.count > 10 * Self.chunkSize)
        let url = FileManager.default.testDirectory.appending(path: "\(UUID().uuidString).mov")
        try content.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let opened = try await openVideo(content)
        let loader = VideoLoader(
            reader: try await opened.vault.openContent(opened.entry.id), onDamage: { Issue.record("Chunk \($0)") },
            onFailure: { Issue.record($0) })
        let asset = loader.makeAsset()
        for seconds in [0, 8.5, 3.2, 9.9] {
            let found = try await Self.pixels(of: asset, at: seconds)
            #expect(try await found == Self.pixels(of: AVURLAsset(url: url), at: seconds), "\(seconds)")
        }
    }

    @Test(.playsVideo) func playsSeeksAndReleases() async throws {
        let model = try await openVideo(await Self.video.value).model
        await model.load()
        weak var item: AVPlayerItem?
        do {
            guard case .video(let video) = model.content else { return #expect(Bool(false), "\(model.content)") }
            item = video.player.currentItem
            #expect(!video.player.allowsExternalPlayback)
            try await wait { video.isReady }
            #expect(abs(video.duration - 10) < 0.2)
            // As when the slider is dragged: the last position wins.
            for target in [2.0, 7, 4, 8] { video.seek(to: target) }
            #expect(video.time == 8)
            try await wait { abs(video.player.currentTime().seconds - 8) < 0.01 }
            video.skip(by: 100)
            #expect(video.time == video.duration)
            video.skip(by: -VideoPlayerModel.skipSeconds)
            #expect(video.time == 0)
            try await wait { !video.isSeeking }
            #expect(video.player.currentTime().seconds < 0.01)
            video.togglePlayback()
            try await wait { video.time > 0.3 }
            video.togglePlayback()
            try await wait { !video.isPlaying }
        }
        model.close()
        try await wait { item == nil }
    }

    private func player(_ model: ViewerModel) throws -> VideoPlayerModel {
        guard case .video(let video) = model.content else { throw ViewerProblem.unreadable }
        video.volume = 0
        return video
    }

    /// A player that knows what the damaged chunk means for the video. It finds that out also without playing.
    private func openDamaged(
        _ chunk: Int, of content: Data, chunkSize: Int = chunkSize
    ) async throws -> (video: VideoPlayerModel, player: RecordingPlayer) {
        let opened = try await openVideo(content, chunkSize: chunkSize)
        await opened.vault.damageChunk(chunk, of: opened.entry.id)
        let player = RecordingPlayer()
        let video = VideoPlayerModel(reader: try await opened.vault.openContent(opened.entry.id), player: player) {
            Issue.record($0)
        }
        video.volume = 0
        try await wait { video.isReady && !video.gaps.isEmpty }
        return (video, player)
    }

    /// Chunk 0 holds also the type of the file.
    @Test(.playsVideo, arguments: [0, 1, 5]) func damagedPartIsSkipped(chunk: Int) async throws {
        let (video, player) = try await openDamaged(chunk, of: await Self.video.value)
        let gap = try #require(video.gaps.first)
        #expect(video.gaps.count == 1)
        // How far apart the writer puts sound and picture of the same time differs from run to run.
        #expect(gap.upperBound < 7)
        #expect((gap.lowerBound < 0.05) == (chunk == 0))
        // On a busy computer the player could get over a short part before the main thread learns about it.
        if chunk > 0 { player.hold(at: (gap.lowerBound + gap.upperBound) / 2) }
        video.togglePlayback()
        try await wait { video.time > gap.upperBound + 0.3 }
        // How late the player reports the damaged part depends on the load, so not where playback was at that time.
        #expect(player.boundaries.count == 1 && abs(player.boundaries[0] - gap.lowerBound) < 0.01)
        #expect(!player.seeks.isEmpty)
        #expect(player.seeks.allSatisfy { abs($0.target - gap.upperBound) < 0.01 }, "\(player.seeks)")
        #expect(player.starts.count == 1)
        #expect(chunk == 0 || player.starts[0] < gap.lowerBound)
        #expect(player.pauses == 0)
        #expect(video.isDamaged)
        // Also when the user moves there.
        video.pause()
        video.seek(to: (gap.lowerBound + gap.upperBound) / 2)
        #expect(video.time == gap.upperBound)
        try await wait { abs(player.currentTime().seconds - gap.upperBound) < 0.01 }
        video.close()
    }

    /// The last chunk holds the index and only a part of the last picture. The player looks for the index from up to
    /// 64 KiB before it. The damaged chunk is the one before it.
    private func openWithDamagedEnd() async throws -> (video: VideoPlayerModel, player: RecordingPlayer) {
        let content = try await Self.video.value
        let index = try #require(content.range(of: Data("moov".utf8), options: .backwards)).lowerBound - 4
        let opened = try await openDamaged(18, of: content, chunkSize: (index - 100_000) / 19)
        #expect(opened.video.gaps.contains { $0.upperBound >= opened.video.duration })
        return opened
    }

    @Test(.playsVideo) func playbackStopsBeforeDamagedEnd() async throws {
        let (video, player) = try await openWithDamagedEnd()
        let gap = try #require(video.gaps.first)
        video.seek(to: 7.5)
        try await wait { !video.isSeeking }
        // On a busy computer the player could get to the end and stop there by itself before the main thread learns
        // that it reached the damaged part.
        player.hold(at: (gap.lowerBound + gap.upperBound) / 2)
        video.togglePlayback()
        try await wait { player.pauses > 0 && !video.isPlaying }
        #expect(!video.isRunning)
        #expect(player.boundaries.count == 1 && abs(player.boundaries[0] - gap.lowerBound) < 0.01)
        video.togglePlayback()
        try await wait { player.starts.count == 2 }
        #expect(abs(player.starts[0] - 7.5) < 0.01)
        #expect(player.starts[1] < 0.01)
        try await wait { video.time > 0.2 }
        video.close()
    }

    /// On a busy device the player gets over the damaged part before the app learns about it, and stops at the end.
    @Test func playbackThatRanOverDamagedEndStartsAgain() async throws {
        let (video, player) = try await openWithDamagedEnd()
        video.seek(to: 7.5)
        try await wait { !video.isSeeking }
        // Past the model, which only learns the new time.
        await player.seek(
            to: CMTime(seconds: video.duration, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try await wait { video.time >= video.duration - 0.1 }
        #expect(!video.isPlaying && !video.isStuck && player.pauses == 0)
        video.togglePlayback()
        try await wait { player.starts.count == 1 }
        #expect(player.starts[0] < 0.01)
        video.close()
    }

    /// The player may wait forever already before the damaged part. Then it stands outside of it.
    @Test func playbackStalledBeforeDamagedEndStartsAgain() async throws {
        let (video, player) = try await openWithDamagedEnd()
        let position = try #require(video.gaps.first).lowerBound - 1
        // The time does not move at all, so it does not matter how late the test looks.
        player.hasNoSound = true
        video.seek(to: position)
        video.togglePlayback()
        try await wait { player.starts.count == 1 }
        try await wait { player.pauses > 0 && !video.isPlaying }
        #expect(abs(player.currentTime().seconds - position) < 0.01)
        #expect(video.time == video.duration)
        video.togglePlayback()
        try await wait { player.starts.count == 2 }
        #expect(player.starts[1] < 0.01)
        video.close()
    }

    @Test func videoWithNothingHealthyEndsInMessage() async throws {
        let content = try await Self.video.value
        let last = (content.count - 1) / Self.chunkSize
        // The index, and everything except the index.
        for damaged in [last...last, 0...last - 1] {
            let opened = try await openVideo(content)
            for chunk in damaged { await opened.vault.damageChunk(chunk, of: opened.entry.id) }
            await opened.model.load()
            if case .video(let video) = opened.model.content {
                try await wait { video.isReady || problem(opened.model) != nil }
                video.togglePlayback()
            }
            try await wait { problem(opened.model) != nil }
            #expect(problem(opened.model) == .vault(.contentDamaged(chunk: damaged.lowerBound)))
        }
        for damaged in [Data(), Data(content.prefix(content.count / 2)), Data(repeating: 7, count: 3_000_000)] {
            let model = try await openVideo(damaged).model
            await model.load()
            try await wait { problem(model) != nil }
            #expect(problem(model) == .unreadable)
        }
    }

    @Test func newBeginningGivesTheSamePictures() async throws {
        let content = try await Self.video.value
        let whole = try await openVideo(content)
        let damaged = try await openVideo(content)
        await damaged.vault.damageChunk(0, of: damaged.entry.id)
        var pictures: [Data] = []
        for opened in [whole, damaged] {
            let reader = try await opened.vault.openContent(opened.entry.id)
            let loader = VideoLoader(reader: reader, onDamage: { #expect($0 == 0) }, onFailure: { Issue.record($0) })
            pictures.append(try await Self.pixels(of: loader.makeAsset(), at: 8.5))
            withExtendedLifetime(loader) {}
        }
        #expect(pictures[0] == pictures[1])
    }

    /// The index lies across chunks, and its name is also a coincidence in the last one.
    @Test func newBeginningPointsToIndex() async throws {
        let vault = InMemoryVaultService(password: "a", chunkSize: 1024)
        try await vault.unlock(password: "a")
        for (before, name, isFound) in [(4090, "moov", true), (4092, "moov", true), (5000, "free", false)] {
            let index =
                Data([0, 0, 0x0B, 0xB8]) + Data(name.utf8) + Data(repeating: 1, count: 2000) + Data("moov".utf8)
            let content = Data(repeating: 2, count: before) + index + Data(repeating: 3, count: 3000 - index.count)
            let reader = try await vault.openContent(try await vault.addFile(named: "a.mp4", content: content).id)
            let beginning = await VideoDamage.newBeginning(for: reader, isQuickTime: false)
            #expect((beginning != nil) == isFound)
            if let beginning {
                let size = beginning.suffix(8).reduce(0) { $0 << 8 | Int($1) }
                #expect(beginning.count == 36)
                #expect(20 + size == before)
            }
        }
    }

    @Test(.playsVideo) func coveringPausesForGood() async throws {
        let vault = InMemoryVaultService(password: "a", chunkSize: Self.chunkSize)
        let entry = try await {
            try await vault.unlock(password: "a")
            return try await vault.addFile(named: "a.mov", content: await Self.video.value)
        }()
        let model = AppModel(service: vault)
        let session = SessionStub()
        model.makePlaybackSession = { session }
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw ViewerProblem.unreadable }
        unlock.password = "a"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw ViewerProblem.unreadable }
        await browser.reload()
        await browser.open(entry.id)
        let viewer = try #require(model.viewer)
        await viewer.load()
        let video = try player(viewer)

        // The way from the player to the lock on the Mac, with made-up notifications and a made-up clock.
        let clock = Clock()
        let autoLock = AutoLock(
            defaults: MemoryDefaults(), minute: .seconds(60), now: { clock.read() },
            onExpire: { model.beginLocking() })
        model.autoLock = autoLock
        let center = NotificationCenter()
        let window = WindowStub()
        let backgroundLock = BackgroundLock(model: model, autoLock: autoLock, defaults: MemoryDefaults())
        // At once the lock would close the video before the test looks at it.
        backgroundLock.minutes = 5
        let monitor = MacLockMonitor(
            model: model, autoLock: autoLock, backgroundLock: backgroundLock, workspaceCenter: NotificationCenter(),
            distributedCenter: NotificationCenter(), appCenter: center, windows: { [window] })
        monitor.observe()
        // The lock asks for the time when it starts to wait and whenever the video starts or stops.
        autoLock.registerActivity()
        var reads = clock.reads
        try await wait { clock.reads > reads }

        try await wait { video.isReady }
        // However late the test looks, the video still plays.
        video.player.actionAtItemEnd = .none
        viewer.isFullScreen = true
        reads = clock.reads
        video.togglePlayback()
        try await wait { viewer.isVideoRunning && video.time > 0.2 && clock.reads > reads }
        clock.now += .seconds(3600)
        #expect(!autoLock.expireIfIdle())
        #expect(session.calls == ["activate"])
        video.controls.toggle()

        reads = clock.reads
        center.post(name: NSApplication.willResignActiveNotification, object: nil)
        #expect(video.player.rate == 0)
        #expect(session.calls == ["activate", "deactivate"])
        try await wait { !viewer.isVideoRunning && clock.reads > reads }
        #expect(viewer.isFullScreen && video.controls.isShown)
        let stoppedAt = video.player.currentTime()
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(video.player.rate == 0)
        #expect(video.player.currentTime() == stoppedAt)
        clock.now += .seconds(299)
        #expect(!autoLock.expireIfIdle())
        clock.now += .seconds(1)
        #expect(autoLock.expireIfIdle())
        guard case .locked = model.phase else { return #expect(Bool(false), "Not locked") }
        withExtendedLifetime(monitor) {}
    }

    private final class Clock {
        var now = ContinuousClock.now
        private(set) var reads = 0

        func read() -> ContinuousClock.Instant {
            reads += 1
            return now
        }
    }

    @Test func lockEndsPlayback() async throws {
        let opened = try await openVideo(await Self.video.value)
        let model = opened.model
        await opened.vault.setFailure(.locked, for: .read)
        await model.load()
        try await wait { calls.locked > 0 }
        guard case .closed = model.content else { return #expect(Bool(false), "\(model.content)") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(calls.locked == 1)
    }
}
#endif
