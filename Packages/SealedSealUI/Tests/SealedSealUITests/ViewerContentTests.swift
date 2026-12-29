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
    static func photo() throws -> Data {
        let size = CGSize(width: 4032, height: 3024)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: 4032, height: 3024, bitsPerComponent: 8, bytesPerRow: 0,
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
        let end = ContinuousClock.now + .seconds(20)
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

    @Test func playerDecodesFrames() async throws {
        // The colors move after 5 seconds, so a frame from another time is found.
        let content = try await VideoViewerTests.makeVideo { context, size, frame in
            Sample.draw(in: context, size: size, shift: frame < 50 ? 0 : 1)
        }
        let model = try await open("a.mov", content)
        await model.load()
        guard case .video(let video) = model.content else { return #expect(Bool(false), "\(model.content)") }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        try #require(video.player.currentItem).add(output)
        try await wait { video.isReady }
        for (seconds, shift) in [(8.0, 1), (2, 0)] {
            video.seek(to: seconds)
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            var frame: Pixels?
            try await wait {
                guard abs(video.player.currentTime().seconds - seconds) < 0.01,
                    output.hasNewPixelBuffer(forItemTime: time),
                    let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
                else { return false }
                let picture = CIImage(cvPixelBuffer: buffer)
                frame = try CIContext().createCGImage(picture, from: picture.extent).map(Pixels.init)
                return true
            }
            let pixels = try #require(frame)
            #expect(pixels.width == 1280 && pixels.height == 720)
            #expect(Sample.isShown(in: pixels, shift: shift), "\(seconds) s")
        }
        model.close()
    }
}
#endif
