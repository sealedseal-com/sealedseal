#if os(macOS)
import AVFoundation
import ImageIO
import PDFKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import SealedSealUI

/// The viewers really draw what is in the file. Checked on pixels, without a window and without sound.
@MainActor @Suite(.serialized) struct ViewerContentTests {
    static func photo(width: Int = 4032, height: Int = 3024) throws -> Data {
        let size = CGSize(width: width, height: height)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        Sample.draw(in: context, size: size)
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(target))
        return data as Data
    }

    /// Every page has the colors in other quarters.
    static func pdf(pages: Int) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for page in 0..<pages {
            context.beginPDFPage(nil)
            Sample.draw(in: context, size: box.size, shift: page)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func open(_ name: String, _ content: Data) async throws -> ViewerModel {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 1 << 20)
        try await vault.unlock(password: "made up")
        let entry = try await vault.addFile(named: name, content: content)
        return ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {}, onLocked: {})
    }

    private func host(_ model: ViewerModel) -> NSHostingView<some View> {
        let host = NSHostingView(
            rootView: ViewerView(model: model).environment(\.colorScheme, .dark).frame(width: 900, height: 700))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func wait(
        at location: SourceLocation = #_sourceLocation, for condition: () throws -> Bool
    ) async throws {
        // The limit only ends a test that would wait forever.
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    @Test func photoIsDrawnAfterLoading() async throws {
        let model = try await open("a.jpg", Self.photo())
        // The view itself starts the loading, as in the app.
        let host = host(model)
        try await wait { if case .photo = model.content { true } else { false } }
        // The next update of the view replaces the spinner. The photo is in the middle, above the controls.
        try await wait {
            let pixels = try Pixels(of: host)
            return [(0.4, 0.4), (0.6, 0.4), (0.4, 0.65), (0.6, 0.65)].enumerated().allSatisfy {
                Sample.isColor($0.offset, pixels.color(atX: $0.element.0, y: $0.element.1))
            }
        }
        model.close()
    }

    @Test func nothingCoversPhoto() async throws {
        let model = try await open("a.jpg", Self.photo())
        let host = host(model)
        try await wait { if case .photo = model.content { true } else { false } }
        // The photo is 4:3 and as high as the content, so a label in any corner of the content would lie over it.
        try await wait {
            let pixels = try Pixels(of: host)
            let columns = stride(from: 0.12, through: 0.88, by: 0.005).filter { abs($0 - 0.5) > 0.01 }
            let rows = stride(from: 0.13, through: 0.88, by: 0.005)
            return rows.allSatisfy { row in
                columns.allSatisfy { column in
                    let color = pixels.color(atX: column, y: row)
                    return Sample.colors.contains { color.distance(to: $0) < 0.2 }
                }
            }
        }
        model.close()
    }

    @Test func pagesOfPDFAreDrawn() async throws {
        let model = try await open("a.pdf", Self.pdf(pages: 3))
        let host = host(model)
        try await wait { if case .pdf = model.content { true } else { false } }
        guard case .pdf(let pdf) = model.content else { return }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return pdf.view?.document != nil
        }
        let document = try #require(pdf.view?.document)
        #expect(document === pdf.document)
        for index in 0..<3 {
            let page = try #require(document.page(at: index))
            let pixels = try Pixels(width: 595, height: 842) { page.draw(with: .mediaBox, to: $0) }
            #expect(Sample.isShown(in: pixels, shift: index), "page \(index)")
        }
        model.close()
    }

    // MARK: Video

    /// 10 seconds, about 20 MB. Every second has the colors in other quarters; noise around them gives the file a
    /// realistic size.
    private static let video = Task {
        try await VideoViewerTests.makeVideo { context, size, frame in
            if let data = context.data { arc4random_buf(data, context.bytesPerRow * context.height) }
            let patches = [0.25, 0.75].flatMap { left in
                [0.25, 0.75].map { top in
                    CGRect(x: size.width * left - 160, y: size.height * top - 90, width: 320, height: 180)
                }
            }
            context.clip(to: patches)
            Sample.draw(in: context, size: size, shift: frame / 10)
        }
    }

    /// Every read takes long, as when many chunks are decrypted on a busy computer.
    private struct SlowReader: ContentReader {
        let reader: any ContentReader
        let delay: Duration
        var entry: CatalogEntry { reader.entry }

        func read(_ range: Range<Int64>) async throws -> Data {
            try await Task.sleep(for: delay)
            return try await reader.read(range)
        }
    }

    private struct Playback {
        let video: VideoPlayerModel
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        let drawing = CIContext()
    }

    private func play(delay: Duration) async throws -> Playback {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 1 << 20)
        try await vault.unlock(password: "made up")
        let entry = try await vault.addFile(named: "a.mov", content: await Self.video.value)
        let reader = SlowReader(reader: try await vault.openContent(entry.id), delay: delay)
        let playback = Playback(video: VideoPlayerModel(reader: reader) { Issue.record($0) })
        try #require(playback.video.player.currentItem).add(playback.output)
        try await wait { playback.video.isReady }
        return playback
    }

    /// Waits for the end of the seek and then for the frame of that time. `currentTime()` changes before the seek
    /// ends, and until then the output still offers the previous frame as a new one.
    private func expectFrame(
        at seconds: Double, in playback: Playback, location: SourceLocation = #_sourceLocation
    ) async throws {
        let (player, output) = (playback.video.player, playback.output)
        try await wait(at: location) { !playback.video.isSeeking }
        #expect(abs(player.currentTime().seconds - seconds) < 0.01, sourceLocation: location)
        #expect(playback.video.time == seconds, sourceLocation: location)
        let index = min(Int(seconds * 10), 99)
        var shownAt = CMTime.invalid
        var found: CVPixelBuffer?
        let end = ContinuousClock.now + .seconds(60)
        let position = player.currentTime()
        var nextRequest = ContinuousClock.now + .seconds(2)
        while found == nil, ContinuousClock.now < end {
            // A decoded frame comes within milliseconds. One that the system failed to decode never comes, so the player
            // has to decode it again. Its position is already checked.
            if ContinuousClock.now > nextRequest {
                for time in [CMTime(seconds: seconds < 5 ? 9 : 1, preferredTimescale: 600), position] {
                    await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                }
                nextRequest = ContinuousClock.now + .seconds(2)
            }
            let buffer = output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: &shownAt)
            if let buffer, abs(shownAt.seconds - Double(index) / 10) < 0.05 {
                found = buffer
            } else {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let item = player.currentItem
        let state = """
            \(seconds) s: time \(player.currentTime().seconds), last frame \(shownAt.seconds), \
            status \(item?.status.rawValue ?? -1), error \(String(describing: item?.error)), \
            seeking \(playback.video.isSeeking), new \(output.hasNewPixelBuffer(forItemTime: player.currentTime()))
            """
        let picture = CIImage(cvPixelBuffer: try #require(found, "\(state)", sourceLocation: location))
        let image = try #require(playback.drawing.createCGImage(picture, from: picture.extent))
        #expect(image.width == 1280 && image.height == 720, sourceLocation: location)
        #expect(try Sample.isShown(in: Pixels(image), shift: index / 10), "\(state)", sourceLocation: location)
    }

    @Test func playerDecodesFrames() async throws {
        let playback = try await play(delay: .zero)
        for seconds in [8.0, 2, 5.5] {
            playback.video.seek(to: seconds)
            try await expectFrame(at: seconds, in: playback)
        }
        playback.video.close()
    }

    /// Seeks that come while the previous one still waits for chunks end at the last position, with its picture.
    @Test(.playsVideo) func quickSeeksWithSlowReadsEndAtLastPosition() async throws {
        let playback = try await play(delay: .milliseconds(60))
        let video = playback.video
        for targets in [[2.0, 7, 4, 8], [1, 9.5, 3], [6, 10], [0]] {
            for target in targets {
                video.seek(to: target)
                // Sometimes the player already asks for the chunks of the position that is being left.
                try await Task.sleep(for: .milliseconds(20))
            }
            try await expectFrame(at: try #require(targets.last), in: playback)
        }
        // Playback asked for during a slow seek starts at its target.
        video.seek(to: 5)
        video.togglePlayback()
        try await wait { !video.isSeeking }
        #expect(video.player.currentTime().seconds > 4.99)
        try await wait { video.time > 5.2 }
        video.close()
    }
}
#endif
