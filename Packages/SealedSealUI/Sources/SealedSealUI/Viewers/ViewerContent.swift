import Foundation
import ImageIO
import PDFKit
import SealedSealCore

/// Why a viewer shows nothing. Like `VaultError`, it never carries names or content.
public enum ViewerProblem: Error, Equatable, Sendable {
    case vault(VaultError)
    /// The vault returned the content, but it is not a readable photo, document or video.
    case unreadable
    /// The player refused a video for a reason that says nothing about the file.
    case notPlayable
    case tooLarge
    case passwordProtected
    /// Bought in a shop whose own app is the only one that can play it.
    case copyProtected

    public var message: LocalizedStringResource {
        switch self {
        case .vault(let error): error.message
        case .unreadable: .viewers("The file is damaged and cannot be displayed.")
        case .notPlayable: .viewers("The video cannot be played right now. Try again.")
        case .tooLarge: .viewers("The file is too large to be displayed.")
        case .passwordProtected: .viewers("PDF files protected with their own password cannot be displayed yet.")
        case .copyProtected:
            .viewers("This video is protected against copying and plays only in the app of the shop it comes from.")
        }
    }

    var canTryAgain: Bool { self == .notPlayable }
}

/// A decoded photo, possibly with fewer pixels than the file has.
struct DecodedPhoto {
    let image: CGImage
    /// The pixels of the photo at its best, so that a better image can replace a smaller one without a jump.
    let size: CGSize
    /// `nil` when no part of the photo is transparent.
    let checkerboard: CGImage?

    init(image: CGImage, size: CGSize) {
        (self.image, self.size) = (image, size)
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        checkerboard = isOpaque ? nil : Checkerboard.image(for: size)
    }

    var isAtItsBest: Bool { CGFloat(image.width) >= size.width }
}

/// Content decoded in memory. Unchecked, because the document is made outside the main actor and only handed over.
enum DecodedContent: @unchecked Sendable {
    case photo(DecodedPhoto)
    case pdf(PDFDocument)
    case text(String)
    /// Decrypted only during playback.
    case video(any ContentReader)
    case noPreview

    /// Everything except a video is in memory at once, so a file that would exhaust it is refused.
    static let maximumSize: Int64 = 1 << 30
    static let maximumTextSize: Int64 = 64 << 20
    /// Limits of a photo decoded ahead: about the pixels of a display, so that a phone has memory for all of them.
    static let maximumNeighborSize: Int64 = 64 << 20
    static let maximumNeighborSide = 3000.0

    /// A photo next to the open one.
    static func neighbor(_ id: FileID, from service: any VaultService) async throws -> DecodedContent {
        let data = try await service.openContent(id).readAll(limit: maximumNeighborSize)
        try Task.checkCancellation()
        return .photo(try PhotoDecoder.photo(data, maximumSide: maximumNeighborSide))
    }

    static func load(_ entry: CatalogEntry, from service: any VaultService) async throws -> DecodedContent {
        // Never read, and so never downloaded either.
        if entry.kind == .other { return .noPreview }
        let reader = try await service.openContent(entry.id)
        switch entry.kind {
        case .photo: return .photo(try PhotoDecoder.photo(await reader.readAll(limit: maximumSize)))
        case .pdf:
            guard let document = ProtectedPDFDocument(data: try await reader.readAll(limit: maximumSize)) else {
                throw ViewerProblem.unreadable
            }
            guard !document.isLocked else { throw ViewerProblem.passwordProtected }
            guard document.pageCount > 0 else { throw ViewerProblem.unreadable }
            return .pdf(document)
        case .text: return .text(TextDecoder.decode(try await reader.readAll(limit: maximumTextSize)))
        case .video: return .video(reader)
        case .other, .folder: throw VaultError.itemNotFound
        }
    }
}

extension ContentReader {
    /// The whole content. Reads in pieces, so that closing the viewer stops the decryption of a large file.
    func readAll(limit: Int64, pieceSize: Int64 = 4 << 20) async throws -> Data {
        guard length <= limit else { throw ViewerProblem.tooLarge }
        var data = Data(capacity: Int(length))
        var offset: Int64 = 0
        while offset < length {
            try Task.checkCancellation()
            let end = min(offset + pieceSize, length)
            data.append(try await read(offset..<end))
            offset = end
        }
        return data
    }
}

/// A document whose text and pages stay in the viewer: PDFKit asks it before copying and printing.
final class ProtectedPDFDocument: PDFDocument {
    override var allowsCopying: Bool { false }
    override var allowsPrinting: Bool { false }
}

enum PhotoDecoder {
    /// A larger photo is scaled down: this many bytes of decoded pixels, and a texture has at most 16,384 per side.
    static let maximumBytes = 400_000_000.0
    static let maximumSide = 16_384.0

    static func decode(_ data: Data, maximumSide: Double) throws -> CGImage {
        try photo(data, maximumSide: maximumSide).image
    }

    /// Decodes the whole photo right away, upright according to its metadata.
    static func photo(_ data: Data, maximumSide: Double = Self.maximumSide) throws -> DecodedPhoto {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { throw ViewerProblem.unreadable }
        // Not the first image for every HEIC file.
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Double,
            let height = properties[kCGImagePropertyPixelHeight] as? Double, width > 0, height > 0
        else { throw ViewerProblem.unreadable }
        let best = bestSide(width: width, height: height, depth: properties[kCGImagePropertyDepth] as? Int ?? 8)
        let decoding: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(min(best, maximumSide).rounded(.down)),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, decoding as CFDictionary) else {
            throw ViewerProblem.unreadable
        }
        let factor = max(1, best.rounded(.down) / Double(max(image.width, image.height)))
        let size = CGSize(
            width: (Double(image.width) * factor).rounded(), height: (Double(image.height) * factor).rounded())
        return DecodedPhoto(image: image, size: size)
    }

    /// The longer side of the photo within the limits. `depth` is in bits for each channel.
    static func bestSide(width: Double, height: Double, depth: Int) -> Double {
        // With 16 bits a pixel takes 8 bytes; 10 bits still fit into 4 bytes.
        let maximumPixels = maximumBytes / (depth > 10 ? 8 : 4)
        let side = max(width, height)
        return side * min(1, (maximumPixels / (width * height)).squareRoot(), maximumSide / side)
    }
}

enum TextDecoder {
    private struct Candidate {
        let encoding: String.Encoding
        let usual: String
        let rare: String
    }

    private static let byteOrderMarks: [(bytes: [UInt8], encoding: String.Encoding)] = [
        ([0xEF, 0xBB, 0xBF], .utf8),
        // Before UTF-16, whose mark is the beginning of this one.
        ([0xFF, 0xFE, 0, 0], .utf32LittleEndian), ([0, 0, 0xFE, 0xFF], .utf32BigEndian),
        ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian),
    ]
    private static let latin2 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.isoLatin2.rawValue)))

    /// Never fails: the last encoding gives every byte some character.
    static func decode(_ data: Data) -> String {
        for mark in byteOrderMarks where data.starts(with: mark.bytes) {
            if let text = String(data: data.dropFirst(mark.bytes.count), encoding: mark.encoding) { return text }
        }
        if let text = String(data: data, encoding: .utf8), !text.contains("\0") { return text }
        let unicode = utf32WithoutMark(data) ?? utf16WithoutMark(data)
        if let unicode, let text = String(data: data, encoding: unicode) { return text }
        return String(data: data, encoding: singleByteEncoding(data)) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// Characters end at 0x10FFFF, so the highest byte of every four is zero and the next one at most 0x10.
    private static func utf32WithoutMark(_ data: Data) -> String.Encoding? {
        guard !data.isEmpty, data.count.isMultiple(of: 4) else { return nil }
        let bytes = [UInt8](data.prefix(4096))
        let units = stride(from: 0, to: bytes.count, by: 4)
        if units.allSatisfy({ bytes[$0 + 3] == 0 && bytes[$0 + 2] <= 0x10 }) { return .utf32LittleEndian }
        if units.allSatisfy({ bytes[$0] == 0 && bytes[$0 + 1] <= 0x10 }) { return .utf32BigEndian }
        return nil
    }

    /// Mostly Latin text in UTF-16 has a zero in every other byte.
    private static func utf16WithoutMark(_ data: Data) -> String.Encoding? {
        guard data.count >= 2, data.count.isMultiple(of: 2) else { return nil }
        var zeros = [0, 0]
        for (offset, byte) in data.prefix(4096).enumerated() where byte == 0 { zeros[offset % 2] += 1 }
        let pairs = min(data.count, 4096) / 2
        if zeros[1] * 2 > pairs, zeros[0] * 10 < pairs { return .utf16LittleEndian }
        if zeros[0] * 2 > pairs, zeros[1] * 10 < pairs { return .utf16BigEndian }
        return nil
    }

    /// Windows 1250 and ISO 8859-2 (Central European) or Windows 1252 (Western European), whichever turns the bytes
    /// above ASCII into the most letters usual in the languages written in it. On a tie the first one wins.
    private static func singleByteEncoding(_ data: Data) -> String.Encoding {
        var counts: [UInt8: Int] = [:]
        for byte in data.prefix(1 << 20) where byte >= 0x80 { counts[byte, default: 0] += 1 }
        let central = "áčďéěíňóřšťúůýžľôäąęłńśźżőűöüßÁČĎÉĚÍŇÓŘŠŤÚŮÝŽĽĄĘŁŃŚŹŻŐŰÖÜ"
        let punctuation = "„“”‘’–—…€«»°§"
        var candidates = [
            Candidate(
                encoding: .windowsCP1252, usual: "àâäæçèéêëíîïñóôöúûüßœåÀÂÄÆÇÈÉÊËÍÎÑÓÔÖÚÛÜŒÅ" + punctuation,
                rare: "ìòùøÌÒÙØ")
        ]
        // ISO 8859-2 has no characters from 0x80 to 0x9F, where Windows 1250 has š, ž, ť, ś, ź and quotation marks.
        // Without them ISO 8859-2 is more probable: the same letters are then where Windows 1250 has ą and ľ.
        if !counts.keys.contains(where: { $0 < 0xA0 }) {
            candidates.append(Candidate(encoding: latin2, usual: central, rare: "ĺŕćĹŔĆ°§"))
        }
        candidates.append(Candidate(encoding: .windowsCP1250, usual: central + punctuation, rare: "ĺŕćĹŔĆ"))
        var best = (encoding: String.Encoding.windowsCP1252, score: -1)
        for candidate in candidates {
            let score = counts.reduce(0) { sum, item in
                guard let text = String(data: Data([item.key]), encoding: candidate.encoding), let letter = text.first
                else { return sum }
                let weight = candidate.usual.contains(letter) ? 2 : candidate.rare.contains(letter) ? 1 : 0
                return sum + item.value * weight
            }
            if score > best.score { best = (candidate.encoding, score) }
        }
        return best.encoding
    }
}
