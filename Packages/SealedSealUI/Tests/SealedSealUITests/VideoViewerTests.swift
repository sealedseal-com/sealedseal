#if os(macOS)
import AVFoundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Plays without a window; the made-up video has no sound.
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
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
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
        await writer.finishWriting()
        return try Data(contentsOf: url)
    }

    private final class Calls { var locked = 0 }
    private let calls = Calls()

    private struct Opened {
        let vault: InMemoryVaultService
        let entry: CatalogEntry
        let model: ViewerModel
    }

    private func openVideo(_ content: Data) async throws -> Opened {
        let vault = InMemoryVaultService(password: "a", chunkSize: Self.chunkSize)
        try await vault.unlock(password: "a")
        let entry = try await vault.addFile(named: "a.mov", content: content)
        let model = ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {},
            onLocked: { [calls] in calls.locked += 1 })
        return Opened(vault: vault, entry: entry, model: model)
    }

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        for _ in 0..<2000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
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
        let loader = VideoLoader(reader: try await opened.vault.openContent(opened.entry.id)) { Issue.record($0) }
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

    @Test func damageEndsInMessage() async throws {
        let content = try await Self.video.value
        let opened = try await openVideo(content)
        let model = opened.model
        await opened.vault.damageChunk(5, of: opened.entry.id)
        await model.load()
        if case .video(let video) = model.content {
            try await wait { video.isReady || problem(model) != nil }
            video.seek(to: 10.0 * 5.5 * Double(Self.chunkSize) / Double(content.count))
        }
        try await wait { problem(model) != nil }
        #expect(problem(model) == .vault(.contentDamaged(chunk: 5)))

        for damaged in [Data(), Data(content.prefix(content.count / 2)), Data(repeating: 7, count: 3_000_000)] {
            let model = try await openVideo(damaged).model
            await model.load()
            try await wait { problem(model) != nil }
            #expect(problem(model) == .unreadable)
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
