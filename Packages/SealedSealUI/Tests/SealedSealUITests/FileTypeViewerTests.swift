#if os(macOS)
import AVFoundation
import ImageIO
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import SealedSealUI

/// PNG, HEIF, WebP and M4V in the viewer, without a window and without sound.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct FileTypeViewerTests {
    private static let chunkSize = 1 << 20

    enum Content: Sendable {
        case png, png16, heif, webP

        /// 800 × 400: the upper half is red and blue, the lower one transparent.
        func data() throws -> Data {
            switch self {
            case .png: try FileTypeViewerTests.picture(.png)
            case .png16: try FileTypeViewerTests.picture(.png, bits: 16)
            case .heif: try FileTypeViewerTests.picture(.heic)
            // The system cannot write WebP. Made with `cwebp -lossless` of libwebp.
            case .webP:
                try #require(
                    Data(
                        base64Encoded: "UklGRk4AAABXRUJQVlA4TEIAAAAvH8NjEBcQ8y8gKPJ/tPkP+MBM2zYlWZLj2neO6P8E3MRO5D/+4z"
                            + "/+4z/+4z/+478HXPif//mf//mf//mf//nfEQE="))
            }
        }
    }

    private nonisolated static func picture(_ type: UTType, bits: Int = 8) throws -> Data {
        let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: 800, height: 400, bitsPerComponent: bits, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | order))
        for (left, blue) in [(0, 0.0), (400, 1.0)] {
            context.setFillColor(CGColor(srgbRed: 1 - blue, green: 0, blue: blue, alpha: 1))
            context.fill(CGRect(x: left, y: 200, width: 400, height: 200))
        }
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(target))
        return data as Data
    }

    private func open(_ name: String, _ content: Data, damaging chunk: Int? = nil) async throws -> ViewerModel {
        let vault = InMemoryVaultService(password: "made up", chunkSize: Self.chunkSize)
        try await vault.unlock(password: "made up")
        let entry = try await vault.addFile(named: name, content: content)
        if let chunk { await vault.damageChunk(chunk, of: entry.id) }
        return ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {}, onLocked: {})
    }

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () throws -> Bool) async throws {
        // The limit only ends a test that would wait forever.
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    private func problem(_ model: ViewerModel) -> ViewerProblem? {
        if case .failed(let problem) = model.content { problem } else { nil }
    }

    // MARK: Pictures

    /// Black and white have a contrast of at least 3 to both squares, which also differ from each other.
    @Test(arguments: [
        ("a.png", Content.png), ("a.PNG", .png16), ("a.heif", .heif), ("a.HIF", .heif), ("a.webp", .webP),
    ])
    func transparentPictureIsOnCheckerboard(name: String, content: Content) async throws {
        let model = try await open(name, content.data())
        await model.load()
        let photo = try #require(model.photo)
        #expect(photo.size == CGSize(width: 800, height: 400) && photo.isAtItsBest)

        let host = NSHostingView(rootView: PhotoPicture(photo: photo, size: photo.size))
        host.frame = CGRect(origin: .zero, size: photo.size)
        try await wait {
            let pixels = try Pixels(of: host)
            let (left, right) = (pixels.color(atX: 0.25, y: 0.25), pixels.color(atX: 0.75, y: 0.25))
            return left.red > 0.8 && left.blue < 0.3 && right.blue > 0.8 && right.red < 0.3
        }
        // The middles of two squares next to each other, 25 points wide.
        let pixels = try Pixels(of: host)
        let squares = [12.5, 37.5].map { pixels.color(atX: $0 / 800, y: 0.78).luminance }
        let (dark, light) = (try #require(squares.min()), try #require(squares.max()))
        #expect((dark + 0.05) / 0.05 >= 3 && 1.05 / (light + 0.05) >= 3)
        #expect((light + 0.05) / (dark + 0.05) > 1.5)
        model.close()
    }

    @Test func opaquePictureHasNoCheckerboard() async throws {
        #expect(try PhotoDecoder.photo(ViewerContentTests.photo(width: 80, height: 60)).checkerboard == nil)
    }

    @Test(arguments: ["a.png", "a.heif", "a.hif", "a.webp"])
    func damagedPictureSaysSo(name: String) async throws {
        for content in [Data(repeating: 7, count: 5000), try Content.png.data().prefix(30)] {
            let model = try await open(name, content)
            await model.load()
            #expect(problem(model) == .unreadable)
        }
    }

    /// 16 bits for each channel take twice the memory, so only half of the pixels fit.
    @Test func deepPictureHasFewerPixels() {
        #expect(PhotoDecoder.bestSide(width: 10_000, height: 5000, depth: 16) == 10_000)
        #expect(PhotoDecoder.bestSide(width: 10_000, height: 10_000, depth: 8) == 10_000)
        #expect(PhotoDecoder.bestSide(width: 10_000, height: 10_000, depth: 10) == 10_000)
        let side = PhotoDecoder.bestSide(width: 10_000, height: 10_000, depth: 16)
        #expect(side > 7000 && side * side * 8 <= PhotoDecoder.maximumBytes * 1.001)
        // A long screenshot.
        #expect(PhotoDecoder.bestSide(width: 1290, height: 38_760, depth: 8) == PhotoDecoder.maximumSide)
    }

    // MARK: Videos

    /// 10 seconds, about 20 MB, without sound.
    private static let video = Task { try await VideoViewerTests.makeVideo(hasSound: false, type: .m4v) }

    @Test(arguments: ["a.m4v", "a.M4V"]) func m4vIsReadyToPlay(name: String) async throws {
        let model = try await open(name, await Self.video.value)
        await model.load()
        guard case .video(let video) = model.content else { throw ViewerProblem.unreadable }
        try await wait { video.isReady }
        #expect(abs(video.duration - 10) < 0.2 && !video.isDamaged)
        model.close()
    }

    /// Also when the chunk with the type of the file is damaged.
    @Test(arguments: [0, 5]) func healthyPartOfDamagedM4VIsFound(chunk: Int) async throws {
        let model = try await open("a.m4v", await Self.video.value, damaging: chunk)
        await model.load()
        guard case .video(let video) = model.content else { throw ViewerProblem.unreadable }
        // It reads the damaged part by itself or for the seek.
        try await wait { video.isReady }
        video.seek(to: Double(chunk) / 2)
        try await wait { !video.gaps.isEmpty }
        #expect(video.isDamaged && problem(model) == nil)
        model.close()
    }

    @Test func damagedM4VSaysSo() async throws {
        for content in [Data(repeating: 7, count: 3_000_000), try await Self.video.value.prefix(2_000_000)] {
            let model = try await open("a.m4v", Data(content))
            await model.load()
            try await wait { problem(model) != nil }
            #expect(problem(model) == .unreadable)
        }
    }

    @Test func protectedM4VSaysWhy() async throws {
        let model = try await open("a.m4v", ProtectedMovie.make(from: await Self.video.value))
        await model.load()
        try await wait { problem(model) != nil }
        #expect(problem(model) == .copyProtected)
        #expect(!ViewerProblem.copyProtected.canTryAgain)
    }

    // MARK: Types

    @Test(arguments: [
        ("a.PNG", UTType.png), ("a.heif", .heif), ("a.hif", .heif), ("a.webp", .webP), ("a.jpg", .jpeg),
    ])
    func draggedFileHasItsType(name: String, type: UTType) {
        let entry = CatalogEntry(
            id: FileID(), parentID: nil, name: name, kind: .photo, layout: nil, createdAt: Date(), modifiedAt: Date())
        #expect(ItemsDrag.type(of: entry) == type)
    }

    @Test(arguments: ["en", "cs"]) func messageNamesEveryType(language: String) throws {
        let text = try StringCatalogTests.text(VaultError.unsupportedType.message, in: language).lowercased()
        for type in FileType.all { #expect(text.contains(type.extensions[0]), "\(type.extensions[0])") }
    }
}

/// Marks the picture of a video as encrypted, as in a film from a shop. Nothing is really encrypted.
private enum ProtectedMovie {
    private static let parents: Set = ["moov", "trak", "mdia", "minf", "stbl"]

    /// The index is at the end, so nothing it points to moves.
    static func make(from movie: Data) -> Data {
        var (result, rest) = (Data(), movie[...])
        while rest.count >= 8 {
            var size = number(rest.prefix(4))
            if size == 1 { size = number(rest.dropFirst(8).prefix(8)) }
            let whole = rest.prefix(size == 0 ? rest.count : size)
            let name = String(bytes: whole.dropFirst(4).prefix(4), encoding: .utf8) ?? ""
            let content = Data(whole.dropFirst(8))
            switch name {
            case _ where parents.contains(name): result += box(name, make(from: content))
            case "stsd": result += box(name, content.prefix(8) + make(from: Data(content.dropFirst(8))))
            case "avc1": result += box("drmi", content + protection)
            default: result += whole
            }
            rest = rest.dropFirst(whole.count)
        }
        return result
    }

    private static var protection: Data {
        let scheme = box("schm", Data(count: 4) + Data("itun".utf8) + Data(count: 4))
        return box("sinf", box("frma", Data("avc1".utf8)) + scheme + box("schi", box("user", Data(count: 4))))
    }

    private static func box(_ name: String, _ content: Data) -> Data {
        withUnsafeBytes(of: UInt32(content.count + 8).bigEndian) { Data($0) } + Data(name.utf8) + content
    }

    private static func number(_ bytes: Data) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }
}
#endif
