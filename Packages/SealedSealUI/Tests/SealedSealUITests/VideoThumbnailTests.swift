#if os(macOS)
import AVFoundation
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Use as Thumbnail in the viewer of a video. Nothing is played.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct VideoThumbnailTests {
    private final class Calls { var changes = 0 }
    private let calls = Calls()

    private nonisolated static let colors = [
        CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1),
        CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
    ]

    /// 10 frames a second. The left half changes its color with every frame, the right half is darker every second.
    private static func makeVideo(isTurned: Bool = false) async throws -> Data {
        try await VideoViewerTests.makeVideo(
            hasSound: false, transform: isTurned ? CGAffineTransform(rotationAngle: .pi / 2) : .identity
        ) { context, size, frame in
            context.setFillColor(colors[frame % 4])
            context.fill(CGRect(origin: .zero, size: size))
            let shade = 1 - CGFloat(frame / 10) / 10
            context.setFillColor(CGColor(srgbRed: shade, green: shade, blue: shade, alpha: 1))
            context.fill(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        }
    }

    private func open(_ content: Data) async throws -> (InMemoryVaultService, ViewerModel) {
        let vault = InMemoryVaultService(password: "a", chunkSize: 1 << 16)
        try await vault.unlock(password: "a")
        let entry = try await vault.addFile(named: "a.mov", content: content)
        let model = ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {}, onLocked: {},
            onThumbnailChange: { [calls] in calls.changes += 1 })
        #expect(!model.canUseAsThumbnail)
        await model.load()
        try await wait { model.canUseAsThumbnail }
        return (vault, model)
    }

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    private func thumbnail(of model: ViewerModel, in vault: InMemoryVaultService) async throws -> Pixels {
        let data = try #require(try await vault.thumbnail(of: model.entry.id))
        return try Pixels(PhotoDecoder.decode(data, maximumSide: 1000))
    }

    /// The last time is the end of the video, where the player shows the last frame.
    @Test(arguments: [false, true]) func takesTheFrameThatIsShown(isTurned: Bool) async throws {
        let (vault, model) = try await open(await Self.makeVideo(isTurned: isTurned))
        guard case .video(let video) = model.content else { throw ViewerProblem.unreadable }
        for (time, frame) in [(0.0, 0), (3.25, 32), (7.95, 79), (video.duration, 99)] {
            video.seek(to: time)
            try await wait { model.canUseAsThumbnail }
            await model.useAsThumbnail()
            #expect(model.thumbnailNotice == .saved)
            let pixels = try await thumbnail(of: model, in: vault)
            let size: (Int, Int) = isTurned ? (288, 512) : (512, 288)
            #expect(pixels.width == size.0 && pixels.height == size.1)
            // Turned to the right, the left side is the top.
            let first = isTurned ? pixels[144, 128] : pixels[128, 144]
            let second = isTurned ? pixels[144, 384] : pixels[384, 144]
            let color = try #require(Self.colors[frame % 4].components)
            #expect(first.distance(to: .init(red: color[0], green: color[1], blue: color[2])) < 0.15, "\(time)")
            let shade = 1 - Double(frame / 10) / 10
            #expect(second.distance(to: .init(red: shade, green: shade, blue: shade)) < 0.08, "\(time)")
        }
        #expect(calls.changes == 4)
        #expect(!video.isPlaying)
        model.close()
        #expect(!model.canUseAsThumbnail && model.thumbnailNotice == nil)
    }

    /// The thumbnail of the video stays as it was.
    @Test func frameBecomesPictureOfTheFolder() async throws {
        let (vault, model) = try await open(await Self.makeVideo())
        #expect(!model.offersFolderPicture && !model.canUseAsFolderPicture)
        let folder = try await vault.createFolder(named: "a", in: nil)
        _ = try await vault.move(model.entry.id, into: folder.id)
        await model.refresh()
        guard case .video(let video) = model.content else { throw ViewerProblem.unreadable }
        video.seek(to: 3.25)
        try await wait { model.canUseAsFolderPicture }
        await model.useAsFolderPicture()
        #expect(model.thumbnailNotice == .folderSaved && calls.changes == 1)
        #expect(try await vault.thumbnail(of: model.entry.id) == nil)
        let data = try #require(try await vault.thumbnail(of: folder.id))
        let pixels = try Pixels(PhotoDecoder.decode(data, maximumSide: 1000))
        #expect(pixels.color(atX: 0.25, y: 0.5).distance(to: .init(red: 1, green: 0, blue: 0)) < 0.15)
        try await vault.moveToTrash(folder.id)
        await model.refresh()
        #expect(!model.canUseAsFolderPicture)
        model.close()
    }

    @Test func noticeDisappears() async throws {
        let (_, model) = try await open(await Self.makeVideo())
        model.noticeDuration = .milliseconds(50)
        await model.useAsThumbnail()
        try await wait { model.thumbnailNotice == nil }
        model.close()
    }

    @Test func isNotOfferedInTheTrash() async throws {
        let (vault, model) = try await open(await Self.makeVideo())
        try await vault.moveToTrash(model.entry.id)
        // The viewer does not know yet.
        await model.useAsThumbnail()
        #expect(model.thumbnailNotice == .failed)
        #expect(calls.changes == 0)
        #expect(!model.canUseAsThumbnail)
        #expect(try await vault.thumbnail(of: model.entry.id) == nil)
        _ = try await vault.restore(model.entry.id)
        await model.refresh()
        #expect(model.canUseAsThumbnail)
        model.close()
    }

    /// Another device moves a folder above the open video to the trash; the entry of the video stays as it was.
    @Test func isNotOfferedInAFolderInTheTrash() async throws {
        let (vault, model) = try await open(await Self.makeVideo())
        let outer = try await vault.createFolder(named: "a", in: nil)
        let inner = try await vault.createFolder(named: "b", in: outer.id)
        _ = try await vault.move(model.entry.id, into: inner.id)
        await model.refresh()
        #expect(model.canUseAsThumbnail)
        try await vault.moveToTrash(outer.id)
        await model.refresh()
        #expect(!model.canUseAsThumbnail)
        _ = try await vault.restore(outer.id)
        await model.refresh()
        #expect(model.canUseAsThumbnail)
        model.close()
    }

    @Test func textsAreInBothLanguages() throws {
        #expect(NSImage(systemSymbolName: "photo.badge.checkmark", accessibilityDescription: nil) != nil)
        for (text, english, czech) in [
            (LocalizedStringResource.viewers("Use as Thumbnail"), "Use as Thumbnail", "Použít jako náhled"),
            (ViewerModel.ThumbnailNotice.saved.text, "The thumbnail was changed.", "Náhled byl změněn."),
        ] {
            #expect(try StringCatalogTests.text(text, in: "en") == english)
            #expect(try StringCatalogTests.text(text, in: "cs") == czech)
        }
    }
}
#endif
