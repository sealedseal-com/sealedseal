import Foundation
import ImageIO
import SealedSealCore
import Testing
import UniformTypeIdentifiers

@testable import SealedSealStorage

/// 13 September 2020, 12:26:40 UTC.
private let taken = Date(timeIntervalSince1970: 1_600_000_000)
/// The modification date of the sources, different from the dates in them.
private let modified = Date(timeIntervalSince1970: 1_650_000_000.5)

@Suite struct OriginalDateTests {
    private let vault: TestVault

    init() throws {
        vault = try TestVault()
    }

    // MARK: Import

    @Test(arguments: [
        ("a.jpg", MadeUpFile.photo("2020:09:13 14:26:40", offset: "+02:00")),
        ("a.mov", .movie(taken)),
        ("a.mp4", .movie(taken, brand: "isom")),
        ("a.pdf", .pdf("D:20200913142640+02'00'")),
    ])
    func dateInFileIsStored(name: String, file: MadeUpFile) async throws {
        let imported = try await vault.create().importFile(at: makeSource(name, file))
        #expect(imported.originalDate == taken)
        #expect(try await vault.open().item(imported.id).originalDate == taken)
    }

    /// Without a date, damaged, cut off and empty.
    @Test(arguments: [
        ("a.jpg", MadeUpFile.photo(nil)), ("a.jpg", .photo("0000:00:00 00:00:00")), ("a.jpg", .noise),
        ("a.jpg", .empty),
        ("a.heic", .noise),
        ("a.mov", .movie(nil)), ("a.mp4", .noise), ("a.mov", .cutMovie), ("a.mov", .empty),
        ("a.pdf", .pdf(nil)), ("a.pdf", .pdf("yesterday")), ("a.pdf", .noise), ("a.pdf", .empty),
        ("a.txt", .noise), ("a.txt", .pdf("D:20200913122640Z")),
    ])
    func modificationDateIsTheFallback(name: String, file: MadeUpFile) async throws {
        let source = try makeSource(name, file)
        let imported = try await vault.create().importFile(at: source)
        #expect(imported.originalDate == modified)
        #expect(try await vault.storedPlaintext(imported) == Data(contentsOf: source))
    }

    @Test func photoWithoutOffsetIsInCurrentTimeZone() async throws {
        let source = try makeSource("a.jpg", .photo("2020:09:13 12:26:40"))
        let expected = taken.addingTimeInterval(-Double(TimeZone.current.secondsFromGMT(for: taken)))
        #expect(try await vault.create().importFile(at: source).originalDate == expected)
    }

    /// The source may have a temporary name; the given one decides the kind.
    @Test(arguments: [
        ("a.JPG", MadeUpFile.photo("2020:09:13 12:26:40", offset: "+00:00")), ("a.MOV", .movie(taken)),
        ("a.mp4", .movie(taken, brand: "isom")), ("a.pdf", .pdf("D:20200913122640Z")),
    ])
    func dateIsReadUnderGivenName(name: String, file: MadeUpFile) async throws {
        let source = try makeSource("export.tmp", file)
        #expect(try await vault.create().importFile(at: source, named: name).originalDate == taken)
    }

    @Test func changesKeepOriginalDate() async throws {
        let store = try vault.create()
        let folder = try await store.createFolder(named: "A", in: nil)
        #expect(folder.originalDate == nil)
        let file = try await store.importFile(at: makeSource("a.pdf", .pdf("D:20200913122640Z")))
        #expect(try await store.rename(file.id, to: "b.pdf").originalDate == taken)
        #expect(try await store.move(file.id, into: folder.id).originalDate == taken)
        try await store.moveToTrash(file.id)
        #expect(try await store.trash().map(\.originalDate) == [taken])
        #expect(try await store.restore(file.id).originalDate == taken)
        await store.close()
        #expect(try await vault.open().item(file.id).originalDate == taken)
    }

    // MARK: Reading the file

    /// iPhone writes the local time with an offset next to the date in the header.
    @Test func movieMetadataWinOverHeader() async throws {
        let source = try makeSource(
            "a.mov", .movie(taken.addingTimeInterval(5000), metadata: "2020-09-13T14:26:40+0200"))
        #expect(await read(source, .video) == taken)
    }

    /// The index is after 8 GB of content, which takes no space on the disk.
    @Test func largeMovieIsNotReadWhole() async throws {
        let source = try makeSource("a.mov", .empty)
        let file = try FileHandle(forWritingTo: source)
        let contentLength: UInt64 = 8 << 30
        try file.write(contentsOf: MadeUpFile.movieType("qt  "))
        // Size 1 means that a 64-bit one follows.
        try file.write(contentsOf: bigEndian(UInt32(1)) + Data("mdat".utf8) + bigEndian(contentLength))
        try file.seek(toOffset: file.offset() - 16 + contentLength)
        try file.write(contentsOf: MadeUpFile.movieIndex(taken))
        try file.close()

        let before = try peakMemory()
        #expect(await read(source, .video) == taken)
        // Other tests running at the same time use memory too.
        #expect(try peakMemory() - before < 1 << 30)
    }

    @Test(arguments: [
        // The epochs of QuickTime and Unix, the distant past and the future.
        -2_082_844_800, 0, -6_000_000_000, 1_700_000_000 + 2 * 86_400,
    ])
    func nonsensicalDateIsIgnored(seconds: TimeInterval) {
        #expect(
            !OriginalDate.isPlausible(
                Date(timeIntervalSince1970: seconds), now: .init(timeIntervalSince1970: 1_700_000_000)))
    }

    @Test(arguments: [-3_000_000_000, -1_000_000_000, 1_600_000_000, 1_700_000_000 + 3600])
    func plausibleDateIsUsed(seconds: TimeInterval) {
        #expect(
            OriginalDate.isPlausible(
                Date(timeIntervalSince1970: seconds), now: .init(timeIntervalSince1970: 1_700_000_000)))
    }

    /// `difference` is in seconds from `taken`; `nil` when the text is not a date.
    struct PhotoDate {
        let text: String
        var offset: String?
        var difference: Double?
    }

    @Test(arguments: [
        PhotoDate(text: "2020:09:13 12:26:40", offset: "+00:00", difference: 0),
        PhotoDate(text: "2020:09:13 12:26:40", offset: "-05:30", difference: 19_800),
        PhotoDate(text: "2020:09:13 12:26:40\0", offset: "+00:00\0", difference: 0),
        // Without a usable offset: Prague, two hours ahead in summer.
        PhotoDate(text: "2020:09:13 12:26:40", difference: -7200),
        PhotoDate(text: "2020:09:13 12:26:40", offset: "   :  ", difference: -7200),
        PhotoDate(text: "2020:09:13 12:26:40", offset: "+99:00", difference: -7200),
        PhotoDate(text: "2020:09:31 12:26:40"), PhotoDate(text: "2020:13:13 12:26:40"),
        PhotoDate(text: "2020:09:13 25:26:40"), PhotoDate(text: "2020:09:13"),
        PhotoDate(text: "    :  :     :  :  "), PhotoDate(text: "2020:٠٩:13 12:26:40"),
        PhotoDate(text: ""),
    ])
    func photoDates(example: PhotoDate) throws {
        let zone = try #require(TimeZone(identifier: "Europe/Prague"))
        #expect(
            OriginalDate.photoDate(example.text, offset: example.offset, timeZone: zone)
                == example.difference.map(taken.addingTimeInterval))
    }

    @Test(
        arguments: [
            ("D:20200913122640Z", 0), ("D:20200913142640+02'00'", 0), ("D:20200913142640+02'00", 0),
            ("D:20200913142640+0200", 0), ("20200913122640Z00'00'", 0), ("D:20200913122640", -7200),
            ("D:202009131226Z", -40),
            ("D:20201399999999Z", nil), ("D:00000000000000Z", nil), ("D:20200913122640 PM", nil),
            ("D:2020٠٩13122640Z", nil), ("D:", nil),
            ("", nil),
        ] as [(String, Double?)])
    func documentDates(text: String, difference: Double?) throws {
        let zone = try #require(TimeZone(identifier: "Europe/Prague"))
        #expect(OriginalDate.documentDate(text, timeZone: zone) == difference.map(taken.addingTimeInterval))
    }

    // MARK: Support

    private func makeSource(_ name: String, _ file: MadeUpFile) throws -> URL {
        let url = try vault.makeSource(name, length: 0)
        try file.content().write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private func read(_ source: URL, _ kind: EntryKind) async -> Date? {
        await OriginalDate.read(from: source, named: source.lastPathComponent, kind: kind, now: Date())
    }

    private func peakMemory() throws -> Int {
        var usage = rusage()
        try #require(getrusage(RUSAGE_SELF, &usage) == 0)
        return usage.ru_maxrss
    }
}

private func bigEndian<Value: FixedWidthInteger>(_ value: Value) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

/// The smallest files the system frameworks read a date from.
enum MadeUpFile: Sendable {
    case empty, noise, cutMovie
    case photo(String?, offset: String? = nil)
    case movie(Date?, brand: String = "qt  ", metadata: String? = nil)
    case pdf(String?)

    func content() throws -> Data {
        switch self {
        case .empty: Data()
        case .noise: Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        case .cutMovie: Self.movieType("qt  ") + Self.movieIndex(taken).prefix(60)
        case .photo(let date, let offset): try Self.photo(date, offset)
        case .movie(let date, let brand, let metadata): Self.movieType(brand) + Self.movieIndex(date, metadata)
        case .pdf(let date): Self.pdf(date)
        }
    }

    private static func photo(_ date: String?, _ offset: String?) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        var exif: [CFString: Any] = [:]
        exif[kCGImagePropertyExifDateTimeOriginal] = date
        exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let properties = [kCGImagePropertyExifDictionary: exif] as CFDictionary
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    static func movieType(_ brand: String) -> Data {
        box("ftyp", Data(brand.utf8) + bigEndian(UInt32(0)) + Data(brand.utf8))
    }

    /// Only the header, no tracks. `metadata` is the date as iPhone writes it.
    static func movieIndex(_ date: Date?, _ metadata: String? = nil) -> Data {
        // Seconds since 1904, 0 when not known.
        let created = UInt32((date?.timeIntervalSince1970).map { $0 + 2_082_844_800 } ?? 0)
        // Dates, 600 units per second, 1 second, normal speed and volume.
        var header = words(0, created, created, 600, 600, 0x10000) + Data([1, 0]) + Data(count: 10)
        header += words(0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000) + Data(count: 24) + words(2)
        var index = box("mvhd", header)
        if let metadata {
            let key = Data("com.apple.quicktime.creationdate".utf8)
            let handler = box("hdlr", words(0, 0) + Data("mdta".utf8) + Data(count: 13))
            let keys = box("keys", words(0, 1, UInt32(key.count + 8)) + Data("mdta".utf8) + key)
            let value = box("data", words(1, 0) + Data(metadata.utf8))
            let list = box("ilst", words(UInt32(value.count + 8), 1) + value)
            index += box("meta", handler + keys + list)
        }
        return box("moov", index)
    }

    private static func box(_ type: String, _ content: Data) -> Data {
        words(UInt32(content.count + 8)) + Data(type.utf8) + content
    }

    private static func words(_ values: UInt32...) -> Data {
        values.reduce(into: Data()) { $0 += bigEndian($1) }
    }

    private static func pdf(_ date: String?) -> Data {
        let objects = [
            "<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[3 0 R]/Count 1>>",
            "<</Type/Page/Parent 2 0 R/MediaBox[0 0 10 10]>>",
            "<</Producer(Made up)\(date.map { "/CreationDate(\($0))" } ?? "")>>",
        ]
        var file = "%PDF-1.4\n"
        var offsets = ""
        for (index, object) in objects.enumerated() {
            offsets += String(format: "%010d 00000 n \n", file.utf8.count)
            file += "\(index + 1) 0 obj\(object)endobj\n"
        }
        let start = file.utf8.count
        file += "xref\n0 5\n0000000000 65535 f \n\(offsets)trailer<</Size 5/Root 1 0 R/Info 4 0 R>>\n"
        return Data((file + "startxref\n\(start)\n%%EOF\n").utf8)
    }
}
