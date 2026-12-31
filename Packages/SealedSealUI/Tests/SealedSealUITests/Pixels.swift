#if os(macOS)
import AppKit
import SwiftUI
import Testing

/// The pixels of a picture in sRGB; the origin is in the top left corner.
struct Pixels {
    struct RGB: Equatable {
        let red, green, blue: Double

        func distance(to other: RGB) -> Double {
            let (red, green, blue) = (red - other.red, green - other.green, blue - other.blue)
            return (red * red + green * green + blue * blue).squareRoot()
        }

        /// Relative luminance according to WCAG.
        var luminance: Double {
            let linear = [red, green, blue].map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
    }

    let width, height: Int
    private let bytes: [UInt8]

    init(width: Int, height: Int, draw: (CGContext) -> Void) throws {
        self.width = width
        self.height = height
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        draw(context)
        let data = try #require(context.data)
        bytes = [UInt8](UnsafeRawBufferPointer(start: data, count: width * height * 4))
    }

    init(_ image: CGImage) throws {
        try self.init(width: image.width, height: image.height) {
            $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
    }

    /// What the view draws now, without any window.
    @MainActor init(of view: NSView) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = try #require(bitmap.cgImage)
        try self.init(image)
    }

    /// One pixel for a point, whatever screen the machine has. A runner of CI has none and draws like this anyway.
    @MainActor init(pointsOf view: NSView) throws {
        view.layoutSubtreeIfNeeded()
        let size = view.bounds.size
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try self.init(try #require(bitmap.cgImage))
    }

    subscript(column: Int, row: Int) -> RGB {
        let start = (row * width + column) * 4
        return RGB(
            red: Double(bytes[start]) / 255, green: Double(bytes[start + 1]) / 255,
            blue: Double(bytes[start + 2]) / 255)
    }

    /// Parts of the width and height, from 0 to 1.
    func color(atX left: Double, y top: Double) -> RGB {
        self[Int(left * Double(width - 1)), Int(top * Double(height - 1))]
    }

    var all: [RGB] { (0..<width * height).map { self[$0 % width, $0 / width] } }
}

/// A made-up picture with visible content: every quarter has another color, so a turned picture is found too.
enum Sample {
    static let colors: [Pixels.RGB] = [
        .init(red: 0.8, green: 0.2, blue: 0.2), .init(red: 0.2, green: 0.7, blue: 0.2),
        .init(red: 0.2, green: 0.3, blue: 0.8), .init(red: 0.8, green: 0.7, blue: 0.2),
    ]

    /// Top left, top right, bottom left, bottom right. `shift` moves the colors by so many quarters.
    static func draw(in context: CGContext, size: CGSize, shift: Int = 0) {
        for index in 0..<4 {
            let color = colors[(index + shift) % 4]
            context.setFillColor(CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1))
            context.fill(
                CGRect(
                    x: size.width / 2 * CGFloat(index % 2), y: index < 2 ? size.height / 2 : 0,
                    width: size.width / 2, height: size.height / 2))
        }
    }

    /// Encoders change colors slightly.
    static func isColor(_ index: Int, _ found: Pixels.RGB) -> Bool { found.distance(to: colors[index % 4]) < 0.2 }

    /// Whether the whole picture is the sample.
    static func isShown(in pixels: Pixels, shift: Int = 0) -> Bool {
        (0..<4).allSatisfy {
            isColor($0 + shift, pixels.color(atX: $0 % 2 == 0 ? 0.25 : 0.75, y: $0 < 2 ? 0.25 : 0.75))
        }
    }
}
#endif
