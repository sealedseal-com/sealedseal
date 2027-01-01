#if os(macOS)
import AVFoundation
import SealedSealCore
import SealedSealFakeCloud
import Testing

@testable import SealedSealUI
@testable import SealedSealVault

/// The viewer of a phone with a video that is only in iCloud, through the whole service. Nothing is played.
@MainActor @Suite(.timeLimit(.minutes(5)), .watchdog) struct StreamedVideoTests {
    private let password = "correct horse battery"
    private let cloud = FakeCloud()

    /// 8 seconds of noise in 720p, several chunks. The index is at the end.
    private static func makeVideo(at url: URL) async throws {
        let (width, height) = (1280, 720)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 24_000_000, AVVideoMaxKeyFrameIntervalKey: 10,
                ],
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<80 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
            let buffer = try #require(created)
            CVPixelBufferLockBaseAddress(buffer, [])
            arc4random_buf(CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    @Test func thumbnailIsTakenWhileStreaming() async throws {
        let mac = await TestDevice(cloud)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        let source = mac.place.directory.appending(path: "video.mov")
        try await Self.makeVideo(at: source)
        let folder = try await mac.service.createFolder(named: "Videos", in: nil).id
        let entry = try await mac.service.importFile(at: source, into: folder) { _ in }
        #expect(try #require(entry.layout).chunkCount >= 4)
        await mac.sync()

        let phone = await TestDevice(cloud, isMac: false)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        let original = try #require(try await phone.service.thumbnail(of: entry.id))
        #expect(try await phone.service.status(of: entry.id).state == .inCloudOnly)

        await cloud.setDuringTransfer { call, _ in
            if call.operation == .loadChunk { try await Task.sleep(for: .milliseconds(100)) }
        }
        var viewer: ViewerModel? = ViewerModel(
            service: phone.service, entry: entry, folderItems: [entry], folderName: nil, onClose: {}, onLocked: {})
        try await {
            let model = try #require(viewer)
            await model.load()
            guard case .video(let video) = model.content else { throw ViewerProblem.unreadable }
            try await wait { model.canUseAsThumbnail }
            video.seek(to: 3)
            try await wait { model.canUseAsThumbnail }
            await model.useAsThumbnail()
            #expect(model.thumbnailNotice == .saved)
            await model.useAsFolderPicture()
            #expect(model.thumbnailNotice == .folderSaved)
            #expect(await !phone.service.cache.isEmpty)
            model.close()
        }()
        viewer = nil
        // Everything decrypted is gone with the viewer, although the vault stays open.
        try await wait { await phone.service.cache.isEmpty }

        let chosen = try #require(try await phone.service.thumbnail(of: entry.id))
        #expect(chosen != original)
        for device in [phone, mac] { await device.sync() }
        #expect(try await mac.service.thumbnail(of: entry.id) == chosen)
        let picture = try #require(try await phone.service.thumbnail(of: folder))
        #expect(try await mac.service.thumbnail(of: folder) == picture)
        #expect(try await mac.service.foldersWithPicture(among: [folder]) == [folder])
        try await mac.service.setPicture(nil, ofFolder: folder)
        for device in [mac, phone] { await device.sync() }
        #expect(try await phone.service.thumbnail(of: folder) == nil)
        #expect(try await phone.service.foldersWithPicture(among: [folder]).isEmpty)
        // No part was downloaded twice.
        let loads = await cloud.calls.filter { $0.operation == .loadChunk }.flatMap(\.names)
        #expect(Set(loads).count == loads.count)
        for device in [phone, mac] { await device.service.engine?.stop() }
    }
}
#endif
