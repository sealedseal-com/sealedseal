import CoreGraphics
import SwiftUI

/// A decoded photo at the given size. Its transparent parts show a checkerboard.
struct PhotoPicture: View {
    let photo: DecodedPhoto
    let size: CGSize

    var body: some View {
        Image(decorative: photo.image, scale: 1).resizable().interpolation(.high)
            .frame(width: size.width, height: size.height)
            .background {
                if let checkerboard = photo.checkerboard {
                    // Only enlarged, so it takes no memory at any zoom.
                    Image(decorative: checkerboard, scale: 1).resizable().interpolation(.none)
                }
            }
    }
}

/// Two grays: black and white stand out against both, any other gray at least against one. The thumbnails in
/// `SealedSealStorage` have the same grays.
enum Checkerboard {
    private static let grays: [UInt8] = [0x60, 0x90]
    /// Along the longer side.
    private static let squares = 32.0

    /// One pixel for each square.
    static func image(for size: CGSize) -> CGImage? {
        let square = max(size.width, size.height) / squares
        guard square > 0 else { return nil }
        let columns = max(1, Int((size.width / square).rounded()))
        let rows = max(1, Int((size.height / square).rounded()))
        let pixels = (0..<rows).flatMap { row in (0..<columns).map { grays[(row + $0) % 2] } }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
            let space = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)
        else { return nil }
        return CGImage(
            width: columns, height: rows, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: columns, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)
    }
}
