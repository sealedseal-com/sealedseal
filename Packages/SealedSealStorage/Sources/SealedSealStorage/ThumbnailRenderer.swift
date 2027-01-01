import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import SealedSealCore
import UniformTypeIdentifiers

/// Makes a small image of a file, replaceable in tests.
protocol ThumbnailRendering: Sendable {
    /// `name` is the one the file gets in the vault; the source itself may have any extension.
    /// `nil` for a file from which no thumbnail can be made.
    func render(_ source: URL, named name: String, kind: EntryKind) async -> Data?
}

/// JPEG in sRGB, at most 512 pixels wide and high, never enlarged, upright and without any metadata of the original.
///
/// The system frameworks read the source in place and the image exists only in memory. Never QuickLook, which keeps
/// previews of its own on the disk.
struct SystemThumbnailRenderer: ThumbnailRendering {
    static let maximumSide = 512
    private static let quality = 0.8
    /// Two grays: black and white stand out against both, any other gray at least against one. The viewer in
    /// `SealedSealUI` has the same ones.
    private static let grays = [0x60, 0x90].map { CGFloat($0) / 255 }
    /// Of one square of the checkerboard.
    private static let squareSide = 32

    @concurrent
    func render(_ source: URL, named name: String, kind: EntryKind) async -> Data? {
        switch kind {
        case .photo: autoreleasepool { Self.photo(source).flatMap(Self.jpeg) }
        case .video: await Self.videoFrame(source, named: name).flatMap(Self.jpeg)
        case .pdf: autoreleasepool { Self.firstPage(source).flatMap(Self.encoded) }
        case .text, .other, .folder: nil
        }
    }

    /// Of a picture that is upright already.
    @concurrent
    static func thumbnail(of image: CGImage) async -> Data? { autoreleasepool { jpeg(image) } }

    private static func photo(_ source: URL) -> CGImage? {
        guard
            let image = CGImageSourceCreateWithURL(
                source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            // The thumbnail inside the file may be tiny or of another picture.
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumSide,
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(
            image, CGImageSourceGetPrimaryImageIndex(image), options as CFDictionary)
    }

    private static func videoFrame(_ source: URL, named name: String) async -> CGImage? {
        let asset = AVURLAsset(source: source, named: name)
        guard let duration = try? await asset.load(.duration) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumSide, height: maximumSide)
        // The beginning is often black. Without this the nearest key frame would do, which may be the first one.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if duration.seconds > 1, let frame = try? await generator.image(at: CMTime(value: 1, timescale: 1)) {
            return frame.image
        }
        // Also for a longer sound with a shorter picture.
        guard !Task.isCancelled else { return nil }
        generator.requestedTimeToleranceAfter = .positiveInfinity
        return try? await generator.image(at: .zero).image
    }

    private static func firstPage(_ source: URL) -> CGContext? {
        guard let document = PDFDocument(url: source), !document.isLocked, let page = document.page(at: 0)
        else { return nil }
        var size = page.bounds(for: .cropBox).size
        if page.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        guard let (context, scale) = canvas(for: size) else { return nil }
        context.scaleBy(x: scale, y: scale)
        // Applies the rotation of the page and moves the crop box to the origin.
        page.draw(with: .cropBox, to: context)
        return context
    }

    /// Drawing the image again leaves out everything but the pixels.
    private static func jpeg(_ image: CGImage) -> Data? {
        guard let (context, _) = canvas(for: CGSize(width: image.width, height: image.height)) else { return nil }
        if image.isTransparent { drawCheckerboard(in: context) }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return encoded(context)
    }

    private static func drawCheckerboard(in context: CGContext) {
        for (row, top) in stride(from: 0, to: context.height, by: squareSide).enumerated() {
            for (column, left) in stride(from: 0, to: context.width, by: squareSide).enumerated() {
                let gray = grays[(row + column) % 2]
                context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
                context.fill(CGRect(x: left, y: top, width: squareSide, height: squareSide))
            }
        }
    }

    /// White, of the given size or scaled down to the limit.
    private static func canvas(for size: CGSize) -> (context: CGContext, scale: CGFloat)? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, CGFloat(maximumSide) / max(size.width, size.height))
        let width = max(1, Int((size.width * scale).rounded()))
        let height = max(1, Int((size.height * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return (context, scale)
    }

    private static func encoded(_ context: CGContext) -> Data? {
        let data = NSMutableData()
        guard let image = context.makeImage(),
            let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

extension CGImage {
    /// Whether some parts may be transparent.
    fileprivate var isTransparent: Bool { ![.none, .noneSkipFirst, .noneSkipLast].contains(alphaInfo) }
}

extension AVURLAsset {
    /// A source of an import. `name` is the one the file gets in the vault.
    convenience init(source: URL, named name: String) {
        let isQuickTime = (name as NSString).pathExtension.lowercased() == "mov"
        self.init(
            url: source,
            options: [
                // Otherwise the extension of the source decides.
                AVURLAssetOverrideMIMETypeKey: isQuickTime ? "video/quicktime" : "video/mp4",
                // A movie can refer to other files and servers.
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            ])
    }
}
