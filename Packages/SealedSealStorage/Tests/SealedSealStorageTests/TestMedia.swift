import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Made-up files with a real picture: the left half is red and the right half blue, unless said otherwise.
enum TestMedia {
    static func photo(
        width: Int, height: Int, as type: UTType = .jpeg, properties: [CFString: Any] = [:]
    ) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        drawHalves(in: context, CGRect(x: 0, y: 0, width: width, height: height))
        return try encoded(context, as: type, properties: properties)
    }

    /// 800 × 400. The lower half is transparent.
    static func picture(_ type: UTType, bits: Int = 8, properties: [CFString: Any] = [:]) throws -> Data {
        let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: 800, height: 400, bitsPerComponent: bits, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | order))
        drawHalves(in: context, CGRect(x: 0, y: 200, width: 800, height: 200))
        return try encoded(context, as: type, properties: properties)
    }

    /// The same as `picture`. The system cannot write WebP, so it was made with `cwebp -lossless` of libwebp. The dated
    /// one has the EXIF date 13 September 2020, 14:26:40 +02:00.
    static func webP(isDated: Bool = false) throws -> Data {
        let plain =
            "UklGRk4AAABXRUJQVlA4TEIAAAAvH8NjEBcQ8y8gKPJ/tPkP+MBM2zYlWZLj2neO6P8E3MRO5D/+4z/+4z/+4z/+478HXPif"
            + "//mf//mf//mf//nfEQE="
        let dated =
            "UklGRuAAAABXRUJQVlA4WAoAAAAYAAAAHwMAjwEAVlA4TEIAAAAvH8NjEBcQ8y8gKPJ/tPkP+MBM2zYlWZLj2neO6P8E3MRO"
            + "5D/+4z/+4z/+4z/+478HXPif//mf//mf//mf//nfEQFFWElGeAAAAE1NACoAAAAIAAGHaQAEAAAAAQAAABoAAAAAAAWQAwAC"
            + "AAAAFAAAAFyQEQACAAAABwAAAHCgAQADAAAAAQABAACgAgAEAAAAAQAAAyCgAwAEAAAAAQAAAZAAAAAAMjAyMDowOToxMyAx"
            + "NDoyNjo0MAArMDI6MDAAAA=="
        return try #require(Data(base64Encoded: isDated ? dated : plain))
    }

    /// The first picture is red and the second one blue. Made with `img2webp`.
    static func animatedWebP() throws -> Data {
        let content =
            "UklGRqgAAABXRUJQVlA4WAoAAAACAAAAHwMAjwEAQU5JTQYAAAD/////AABBTk1GOgAAAAAAAAAAAB8DAI8BAGQAAAJWUDhM"
            + "IgAAAC8fw2MABxD9j/4HABTp/3+K6H/qf//73//+97///e//IwBBTk1GOgAAAAAAAAAAAB8DAI8BAGQAAABWUDhMIgAAAC8f"
            + "w2MABxDR//4HABTp/3+K6H/qf//73//+97///e//IwA="
        return try #require(Data(base64Encoded: content))
    }

    private static func encoded(
        _ context: CGContext, as type: UTType, properties: [CFString: Any]
    ) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// One page. The halves fill the crop box, outside it the page is black.
    static func pdf(mediaBox: CGRect, cropBox: CGRect) throws -> Data {
        let data = NSMutableData()
        var box = mediaBox
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        let crop = withUnsafeBytes(of: cropBox) { Data($0) }
        context.beginPDFPage([kCGPDFContextCropBox: crop] as CFDictionary)
        context.fill(mediaBox)
        drawHalves(in: context, cropBox)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// 640 × 320 in 10 frames per second. The first half of the time, or always, it is black.
    static func movie(
        seconds: Double, transform: CGAffineTransform = .identity, isBlack: Bool = false, type: AVFileType = .mov
    ) async throws -> Data {
        let url = FileManager.default.testDirectory.appending(path: "\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let (width, height) = (640, 320)
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frames = Int(seconds * 10)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var created: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &created)
            let buffer = try #require(created)
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = try #require(
                CGContext(
                    data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
            let area = CGRect(x: 0, y: 0, width: width, height: height)
            context.fill(area)
            if !isBlack, frame >= frames / 2 { drawHalves(in: context, area) }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return try Data(contentsOf: url)
    }

    private static func drawHalves(in context: CGContext, _ area: CGRect) {
        let halves = area.divided(atDistance: area.width / 2, from: .minXEdge)
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(halves.slice)
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(halves.remainder)
    }
}

/// A decoded thumbnail.
struct Picture {
    enum Color { case red, blue, white, other }

    let type: String?
    let width: Int
    let height: Int
    let properties: [CFString: Any]
    private let pixels: [UInt8]

    init(_ data: Data) throws {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        type = CGImageSourceGetType(source) as String?
        properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        (width, height) = (image.width, image.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try #require(
                CGContext(
                    data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: area)
        }
        self.pixels = pixels
    }

    var size: [Int] { [width, height] }

    /// Relative luminance according to WCAG, at the same position as `color`.
    func luminance(_ across: Double, _ down: Double) -> Double {
        let start = (Int(down * Double(height)) * width + Int(across * Double(width))) * 4
        let linear = pixels[start..<start + 3].map { byte in
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    /// The position is from 0 to 1 from the top left corner.
    func color(_ across: Double, _ down: Double) -> Color {
        let start = (Int(down * Double(height)) * width + Int(across * Double(width))) * 4
        let isHigh = pixels[start..<start + 3].map { $0 > 150 }
        let isLow = pixels[start..<start + 3].map { $0 < 100 }
        if isHigh[0], isLow[1], isLow[2] { return .red }
        if isLow[0], isLow[1], isHigh[2] { return .blue }
        return isHigh == [true, true, true] ? .white : .other
    }
}
