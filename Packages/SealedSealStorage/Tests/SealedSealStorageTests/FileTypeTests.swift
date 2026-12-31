import CoreGraphics
import Foundation
import ImageIO
import SealedSealCore
import Testing
import UniformTypeIdentifiers

@testable import SealedSealStorage

/// PNG, HEIF, WebP and M4V: the import, the shared files, the thumbnails and the memory they need.
@Suite(.timeLimit(.minutes(5))) struct FileTypeTests {
    private let vault: TestVault

    init() throws { vault = try TestVault() }

    enum Content: Sendable {
        case png, png16, heif, webP, movie

        func data() async throws -> Data {
            switch self {
            case .png: try TestMedia.picture(.png)
            case .png16: try TestMedia.picture(.png, bits: 16)
            case .heif: try TestMedia.picture(.heic)
            case .webP: try TestMedia.webP()
            case .movie: try await TestMedia.movie(seconds: 1.2, type: .m4v)
            }
        }
    }

    // MARK: Import and sharing

    @Test(arguments: [
        ("a.png", Content.png), ("a.PNG", .png16), ("a.heif", .heif), ("a.HIF", .heif), ("a.webp", .webP),
        ("a.WEBP", .webP), ("a.m4v", .movie), ("a.M4V", .movie),
    ])
    func fileIsStoredUnchangedWithThumbnail(name: String, content: Content) async throws {
        let kind = name.lowercased().hasSuffix("m4v") ? EntryKind.video : .photo
        let source = try makeSource(name, await content.data())
        let store = try vault.create()
        let entry = try await store.importFile(at: source)
        #expect(entry.kind == kind && entry.name == name)
        #expect(try await vault.storedPlaintext(entry) == Data(contentsOf: source))
        try expectHalves(await store.thumbnail(of: entry.id))

        // The way of the share extension.
        let handoff = try TestHandoff()
        try await handoff.writer().write(source)
        let shared = try handoff.open(#require(handoff.names(in: "ready").first))
        #expect(shared.entry.kind == kind && shared.entry.name == name)
        #expect(try shared.content == Data(contentsOf: source))
        try expectHalves(shared.thumbnail)
    }

    /// Noise and a file cut off in its header.
    @Test(arguments: ["a.png", "a.heif", "a.hif", "a.webp", "a.m4v"])
    func damagedFileIsStoredWithoutThumbnail(name: String) async throws {
        let whole: Content =
            switch (name as NSString).pathExtension {
            case "png": .png
            case "webp": .webP
            case "m4v": .movie
            default: .heif
            }
        let store = try vault.create()
        for content in [Data(repeating: 7, count: 5000), try await whole.data().prefix(30)] {
            let source = try makeSource(name, content)
            let entry = try await store.importFile(at: source)
            #expect(try await store.thumbnail(of: entry.id) == nil)
            #expect(try await vault.storedPlaintext(entry) == content)
        }
    }

    @Test func animatedPictureHasThumbnailOfTheFirst() async throws {
        let picture = try Picture(#require(await thumbnail(of: TestMedia.animatedWebP(), named: "a.webp")))
        #expect(picture.color(0.25, 0.5) == .red && picture.color(0.75, 0.5) == .red)
    }

    @Test(arguments: [("a.png", UTType.png), ("a.heif", .heic), ("a.webp", .webP)])
    func dateInPictureIsUsed(name: String, type: UTType) async throws {
        let exif: [CFString: Any] = [
            kCGImagePropertyExifDateTimeOriginal: "2020:09:13 14:26:40",
            kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
        ]
        let content =
            type == .webP
            ? try TestMedia.webP(isDated: true)
            : try TestMedia.picture(type, properties: [kCGImagePropertyExifDictionary: exif])
        let entry = try await vault.create().importFile(at: makeSource(name, content))
        #expect(entry.originalDate == Date(timeIntervalSince1970: 1_600_000_000))
    }

    // MARK: Transparency

    /// Black and white have a contrast of at least 3 to both squares, which also differ from each other.
    @Test(arguments: [("a.png", Content.png), ("a.png", .png16), ("a.heif", .heif), ("a.webp", .webP)])
    func transparentPartIsCheckered(name: String, content: Content) async throws {
        let picture = try Picture(#require(await thumbnail(of: content.data(), named: name)))
        // The middles of two squares next to each other, 32 pixels wide.
        let squares = [16, 48].map { picture.luminance(Double($0) / 512, 0.8) }
        let (dark, light) = (try #require(squares.min()), try #require(squares.max()))
        #expect((dark + 0.05) / 0.05 >= 3 && 1.05 / (light + 0.05) >= 3)
        #expect((light + 0.05) / (dark + 0.05) > 1.5)
    }

    @Test func opaquePictureHasNoSquares() async throws {
        let picture = try Picture(
            #require(await thumbnail(of: TestMedia.photo(width: 600, height: 300, as: .png), named: "a.png")))
        for left in stride(from: 0.02, to: 0.48, by: 0.02) { #expect(picture.color(left, 0.9) == .red) }
    }

    // MARK: Memory

    /// Bytes for each pixel, measured with pictures of 50 megapixels: see `docs/local-storage.md`.
    @Test func memoryIsEstimatedByContent() async throws {
        let pixels = 800 * 400
        let examples: [(Content, Int)] = [(.png, 4), (.png16, 8), (.webP, 8)]
        for (content, bytes) in examples {
            // The name says nothing about the content.
            let source = try makeSource("export.tmp", await content.data())
            #expect(ThumbnailMemory.needed(for: source, kind: .photo) == bytes * pixels, "\(content)")
        }
        #expect(ThumbnailMemory.needed(for: try vault.makeSource("a.m4v", length: 10), kind: .video) == 64 << 20)
    }

    /// Only a picture coded by parts is decoded by parts.
    @Test func memoryOfHEIFDependsOnItsParts() throws {
        let whole = try makeSource("a.heif", TestMedia.photo(width: 400, height: 300, as: .heic))
        #expect(ThumbnailMemory.needed(for: whole, kind: .photo) >= 8 * 400 * 300)
        let (width, height) = (6000, 4000)
        let parts = try makeSource("b.heif", TestMedia.photo(width: width, height: height, as: .heic))
        let needed = ThumbnailMemory.needed(for: parts, kind: .photo)
        #expect(needed >= width * height && needed < 2 * width * height)
    }

    @Test func lowMemorySkipsThumbnailOfDeepPicture() async throws {
        let handoff = try TestHandoff()
        let source = try handoff.makeSource("a.png", TestMedia.picture(.png, bits: 16))
        let needed = ThumbnailMemory.reserve + 8 * 800 * 400
        for (memory, hasThumbnail) in [(needed - 1, false), (needed, true)] {
            let before = Set(handoff.names(in: "ready"))
            try await handoff.writer(availableMemory: memory).write(source)
            let name = try #require(Set(handoff.names(in: "ready")).subtracting(before).first)
            #expect(try (handoff.open(name).thumbnail != nil) == hasThumbnail)
        }
    }

    // MARK: Support

    private func makeSource(_ name: String, _ content: Data) throws -> URL {
        let url = try vault.makeSource(name, length: 0)
        try content.write(to: url)
        return url
    }

    private func thumbnail(of content: Data, named name: String) async throws -> Data? {
        let store = try vault.create()
        return try await store.thumbnail(of: store.importFile(at: makeSource(name, content)).id)
    }

    private func expectHalves(_ thumbnail: Data?, at location: SourceLocation = #_sourceLocation) throws {
        let picture = try Picture(#require(thumbnail, sourceLocation: location))
        #expect(picture.size == [512, 256], sourceLocation: location)
        #expect(picture.color(0.25, 0.25) == .red, sourceLocation: location)
        #expect(picture.color(0.75, 0.25) == .blue, sourceLocation: location)
    }
}
