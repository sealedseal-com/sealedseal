#if os(macOS)
import AVFoundation
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Plays without a window; the sound of the made-up video is silence.
@MainActor @Suite(.serialized) struct VideoViewerTests {
    private static let chunkSize = 1 << 20
    static let video = Task { try await makeVideo() }

    /// 10 seconds in 720p with the index at the end of the file. Without `draw` it is noise of about 20 MB.
    static func makeVideo(
        draw: ((_ context: CGContext, _ size: CGSize, _ frame: Int) -> Void)? = nil
    ) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let (width, height, frames) = (1280, 720, 100)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 16_000_000, AVVideoMaxKeyFrameIntervalKey: 10,
                ],
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        let sound = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
        writer.add(sound)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var soundCount = 0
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
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), sourceLocation: location)
    }

    private func problem(_ model: ViewerModel) -> ViewerProblem? {
        if case .failed(let problem) = model.content { problem } else { nil }
    }

    private nonisolated static func pixels(of asset: AVAsset, at seconds: Double) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        return try #require(image.dataProvider?.data) as Data
    }

    @Test func loaderGivesTheSamePicturesAsTheFile() async throws {
        let content = try await Self.video.value
        #expect(content.count > 10 * Self.chunkSize)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mov")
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

    @Test func playsSeeksAndReleases() async throws {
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
            video.togglePlayback()
            try await wait { video.isPlaying && video.time > 0.3 && video.time < 5 }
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

    /// Chunk 0 holds also the type of the file.
    @Test(arguments: [0, 1, 5]) func damagedPartIsSkipped(chunk: Int) async throws {
        let opened = try await openVideo(await Self.video.value)
        await opened.vault.damageChunk(chunk, of: opened.entry.id)
        await opened.model.load()
        let video = try player(opened.model)
        try await wait { video.isReady }
        video.togglePlayback()
        try await wait { !video.gaps.isEmpty }
        let gap = try #require(video.gaps.first)
        #expect(video.gaps.count == 1)
        // How far apart the writer puts sound and picture of the same time differs from run to run.
        #expect(gap.upperBound < 7)
        #expect((gap.lowerBound < 0.05) == (chunk == 0))
        var shown: [Double] = []
        try await wait {
            if !video.isSeeking { shown.append(video.player.currentTime().seconds) }
            return video.time > gap.upperBound + 0.3
        }
        // The observer may be a little late.
        #expect(!shown.contains { gap.lowerBound + 0.1 < $0 && $0 < gap.upperBound - 0.01 }, "\(shown)")
        #expect(chunk == 0 || shown.contains { $0 < gap.lowerBound })
        #expect(video.isRunning)
        #expect(video.isDamaged)
        // Also when the user moves there.
        video.togglePlayback()
        video.seek(to: (gap.lowerBound + gap.upperBound) / 2)
        #expect(video.time == gap.upperBound)
        try await wait { abs(video.player.currentTime().seconds - gap.upperBound) < 0.01 }
        #expect(problem(opened.model) == nil)
        opened.model.close()
    }

    @Test func playbackStopsBeforeDamagedEnd() async throws {
        let content = try await Self.video.value
        // The last chunk holds the index and only a part of the last picture. The player looks for the index from up to
        // 64 KiB before it.
        let index = try #require(content.range(of: Data("moov".utf8), options: .backwards)).lowerBound - 4
        let opened = try await openVideo(content, chunkSize: (index - 100_000) / 19)
        await opened.vault.damageChunk(18, of: opened.entry.id)
        await opened.model.load()
        let video = try player(opened.model)
        try await wait { video.isReady }
        video.seek(to: 7.5)
        video.togglePlayback()
        try await wait { video.gaps.contains { $0.upperBound >= video.duration } && !video.isPlaying && video.time > 8 }
        #expect(video.player.currentTime().seconds < 9.6)
        #expect(!video.isRunning)
        video.togglePlayback()
        try await wait { video.isRunning && video.time > 0.2 && video.time < 3 }
        #expect(problem(opened.model) == nil)
        opened.model.close()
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

    @Test func coveringPausesForGood() async throws {
        let vault = InMemoryVaultService(password: "a", chunkSize: Self.chunkSize)
        let entry = try await {
            try await vault.unlock(password: "a")
            return try await vault.addFile(named: "a.mov", content: await Self.video.value)
        }()
        let model = AppModel(service: vault)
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
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let clock = Clock()
        let autoLock = AutoLock(
            defaults: try #require(UserDefaults(suiteName: name)), minute: .seconds(60), now: { clock.now },
            onExpire: { model.beginLocking() })
        model.autoLock = autoLock
        let center = NotificationCenter()
        let monitor = MacLockMonitor(
            model: model, autoLock: autoLock, workspaceCenter: NotificationCenter(),
            distributedCenter: NotificationCenter(), appCenter: center, windows: { [] })
        monitor.observe()
        autoLock.registerActivity()

        try await wait { video.isReady }
        viewer.isFullScreen = true
        video.togglePlayback()
        try await wait { viewer.isVideoRunning && video.time > 0.2 }
        try await Task.sleep(for: .milliseconds(50))
        clock.now += .seconds(3600)
        #expect(!autoLock.expireIfIdle())

        center.post(name: NSApplication.willResignActiveNotification, object: nil)
        #expect(video.player.rate == 0)
        try await wait { !viewer.isVideoRunning }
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

    private final class Clock { var now = ContinuousClock.now }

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
