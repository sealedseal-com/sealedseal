import Foundation
import ImageIO
import PDFKit
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite(.timeLimit(.minutes(5))) struct ThumbnailTests {
    private let vault: TestVault

    init() throws {
        vault = try TestVault()
    }

    // MARK: Pictures

    @Test func photoThumbnailIsSmallAndUpright() async throws {
        let photo = try TestMedia.photo(
            width: 2000, height: 1000,
            properties: [
                kCGImagePropertyOrientation: 6,
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 50.0, kCGImagePropertyGPSLatitudeRef: "N",
                ],
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Made-up comment"],
            ])
        #expect(try Picture(photo).properties[kCGImagePropertyGPSDictionary] != nil)

        let data = try #require(try await thumbnail(of: photo, named: "a.jpg"))
        let picture = try Picture(data)
        #expect(picture.type == "public.jpeg")
        #expect(picture.size == [256, 512])
        // The left side of the stored picture is the top of the photo.
        #expect(picture.color(0.5, 0.1) == .red)
        #expect(picture.color(0.5, 0.9) == .blue)
        #expect(picture.properties[kCGImagePropertyGPSDictionary] == nil)
        #expect((picture.properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        let exif = picture.properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifUserComment] == nil)
    }

    @Test func smallPhotoIsNotEnlarged() async throws {
        let data = try await thumbnail(of: TestMedia.photo(width: 100, height: 80), named: "a.jpg")
        #expect(try Picture(#require(data)).size == [100, 80])
    }

    /// Only the crop box, turned as the page is.
    @Test func pdfThumbnailIsTheFirstPage() async throws {
        let content = try TestMedia.pdf(
            mediaBox: CGRect(x: 0, y: 0, width: 1200, height: 900),
            cropBox: CGRect(x: 100, y: 200, width: 1024, height: 512))
        let picture = try Picture(#require(await thumbnail(of: content, named: "a.pdf")))
        #expect(picture.size == [512, 256])
        #expect(picture.color(0.02, 0.05) == .red)
        #expect(picture.color(0.98, 0.95) == .blue)

        let document = try #require(PDFDocument(data: content))
        document.page(at: 0)?.rotation = 90
        let turnedContent = try #require(document.dataRepresentation())
        let turned = try Picture(#require(await thumbnail(of: turnedContent, named: "a.pdf")))
        #expect(turned.size == [256, 512])
        #expect(turned.color(0.5, 0.02) == .red)
        #expect(turned.color(0.5, 0.98) == .blue)
    }

    @Test func emptyPageIsWhite() async throws {
        let document = PDFDocument()
        document.insert(PDFPage(), at: 0)
        let data = try await thumbnail(of: #require(document.dataRepresentation()), named: "a.pdf")
        #expect(try Picture(#require(data)).color(0.5, 0.5) == .white)
    }

    /// The first half is black, so the picture must be from 1 second. The source may have any extension.
    @Test(arguments: ["a.mov", "a.mp4"])
    func videoThumbnailIsFromTheFirstSecond(name: String) async throws {
        let movie = try await TestMedia.movie(seconds: 1.2)
        let picture = try Picture(#require(await thumbnail(of: movie, named: name, source: "export.tmp")))
        #expect(picture.size == [512, 256])
        #expect(picture.color(0.25, 0.5) == .red)
        #expect(picture.color(0.75, 0.5) == .blue)
    }

    @Test func shortTurnedVideoHasUprightThumbnail() async throws {
        let movie = try await TestMedia.movie(seconds: 0.5, transform: CGAffineTransform(rotationAngle: .pi / 2))
        #expect(try Picture(#require(await thumbnail(of: movie, named: "a.mov"))).size == [256, 512])
    }

    // MARK: Files without a thumbnail

    @Test(arguments: ["a.jpg", "a.heic", "a.mov", "a.mp4", "a.pdf", "a.txt"])
    func brokenFileStillImports(name: String) async throws {
        let source = try vault.makeSource(name, length: 5000)
        let store = try vault.create()
        let entry = try await store.importFile(at: source)
        #expect(try await store.thumbnail(of: entry.id) == nil)
        #expect(try await vault.storedPlaintext(entry) == Data(contentsOf: source))
        #expect(try vault.query("SELECT * FROM thumbnails").isEmpty)
        #expect(try vault.query("SELECT * FROM outbox WHERE kind = 'thumbnail'").isEmpty)
    }

    @Test func protectedPDFHasNoThumbnail() async throws {
        let box = CGRect(x: 0, y: 0, width: 100, height: 100)
        let document = try #require(PDFDocument(data: TestMedia.pdf(mediaBox: box, cropBox: box)))
        let content = try #require(
            document.dataRepresentation(options: [
                PDFDocumentWriteOption.userPasswordOption: "a", PDFDocumentWriteOption.ownerPasswordOption: "b",
            ]))
        #expect(try #require(PDFDocument(data: content)).isLocked)
        #expect(try await thumbnail(of: content, named: "a.pdf") == nil)
    }

    // MARK: Storage

    @Test func thumbnailIsStoredSealed() async throws {
        let store = try vault.create()
        let source = try makeSource("a.jpg", TestMedia.photo(width: 2000, height: 1000))
        let entry = try await store.importFile(at: source)
        let thumbnail = try #require(try await store.thumbnail(of: entry.id))
        #expect(
            try vault.query("SELECT operation FROM outbox WHERE kind = 'thumbnail' AND key = ?", [.text(entry.id.hex)])
                == [[.text("save")]])
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.thumbnail(of: entry.id) }

        guard case .blob(let sealed)? = try vault.query("SELECT sealed FROM thumbnails").first?.first else {
            Issue.record("No thumbnail is stored")
            return
        }
        #expect(try ThumbnailCipher(vaultKey: vault.vaultKey).open(sealed, for: entry.id) == thumbnail)
        #expect(try await vault.open().thumbnail(of: entry.id) == thumbnail)

        // The start of the JPEG and a piece from the middle of it are in no file of the vault.
        let samples = [thumbnail.prefix(16), thumbnail.dropFirst(thumbnail.count / 2).prefix(16)]
        var isRowFound = false
        for path in try FileManager.default.subpathsOfDirectory(atPath: vault.root.path) {
            guard let content = FileManager.default.contents(atPath: vault.root.appending(path: path).path)
            else { continue }
            for sample in samples { #expect(content.range(of: sample) == nil) }
            if content.range(of: sealed.prefix(32)) != nil { isRowFound = true }
        }
        // Also proves that the search finds what is there.
        #expect(isRowFound)
    }

    @Test func unreadableThumbnailIsNil() async throws {
        let store = try vault.create(thumbnails: FakeRenderer { Data("thumbnail".utf8) })
        let first = try await store.importFile(at: vault.makeSource("a.jpg", length: 10))
        let second = try await store.importFile(at: vault.makeSource("b.jpg", length: 10))
        #expect(try await store.thumbnail(of: second.id) == Data("thumbnail".utf8))
        _ = try vault.query(
            "UPDATE thumbnails SET sealed = (SELECT sealed FROM thumbnails WHERE file_id = ?) WHERE file_id = ?",
            [.text(first.id.hex), .text(second.id.hex)])
        // Of another file.
        #expect(try await store.thumbnail(of: second.id) == nil)
        _ = try vault.query("UPDATE thumbnails SET sealed = x'00'")
        #expect(try await store.thumbnail(of: first.id) == nil)
        #expect(try await store.thumbnail(of: FileID()) == nil)
        #expect(try await store.children(of: nil) == [first, second])
    }

    @Test func thumbnailStaysAfterReleaseAndGoesWithTheFile() async throws {
        let store = try vault.create(thumbnails: FakeRenderer { Data("thumbnail".utf8) })
        let entry = try await store.importFile(at: vault.makeSource("a.jpg", length: 3000))
        try await store.markUploaded(entry.id)
        try await store.release(entry.id)
        #expect(try await store.status(of: entry.id).state == .inCloudOnly)
        #expect(try await store.thumbnail(of: entry.id) == Data("thumbnail".utf8))

        try await store.moveToTrash(entry.id)
        #expect(try await store.thumbnail(of: entry.id) == Data("thumbnail".utf8))
        try await store.deletePermanently(entry.id)
        #expect(try await store.thumbnail(of: entry.id) == nil)
        #expect(try vault.query("SELECT * FROM thumbnails").isEmpty)
    }

    /// The content fits, the thumbnail does not.
    @Test func fullDatabaseAddsNothing() async throws {
        let store = try vault.create(thumbnails: FakeRenderer { Data(count: 1_000_000) })
        let before = try vault.snapshot()
        try await store.stopDatabaseGrowth()
        await #expect(throws: StorageError.diskFull) {
            try await store.importFile(at: vault.makeSource("a.jpg", length: 3000))
        }
        #expect(try vault.snapshot() == before)
        #expect(try await store.children(of: nil).isEmpty)
    }

    @Test(arguments: [true, false])
    func renderingEndsWithTheImport(isClosed: Bool) async throws {
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let store = try vault.create(
            thumbnails: FakeRenderer {
                start.yield()
                // Ends only when it is cancelled.
                try? await Task.sleep(for: .seconds(600))
                return Data("thumbnail".utf8)
            })
        let before = try vault.snapshot()
        let source = try vault.makeSource("a.jpg", length: 3000)
        let task = Task { try await store.importFile(at: source) }
        for await _ in started { break }
        if isClosed {
            await store.close()
            await #expect(throws: StorageError.closed) { try await task.value }
        } else {
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        #expect(try vault.snapshot() == before)
    }

    // MARK: Chosen by the user

    @Test func chosenThumbnailReplacesTheOriginalForGood() async throws {
        let store = try vault.create(thumbnails: FakeRenderer { Data("thumbnail".utf8) })
        let video = try await store.importFile(at: vault.makeSource("a.mov", length: 10))
        let source = try #require(
            CGImageSourceCreateWithData(TestMedia.photo(width: 2000, height: 1000) as CFData, nil))
        let frame = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try await store.setThumbnail(frame, of: video.id)
        let chosen = try #require(try await store.thumbnail(of: video.id))
        let picture = try Picture(chosen)
        #expect(picture.type == "public.jpeg")
        #expect(picture.size == [512, 256])
        #expect(picture.color(0.25, 0.5) == .red)
        #expect(picture.color(0.75, 0.5) == .blue)
        // The entry does not change.
        #expect(try await store.item(video.id) == video)
        await store.close()
        #expect(try await vault.open().thumbnail(of: video.id) == chosen)
        #expect(
            try vault.query("SELECT operation, choice FROM outbox WHERE kind = 'thumbnail'")
                == [[.text("save"), .int(1)]])
    }

    @Test func onlyVideoOutsideTheTrashGetsAnotherThumbnail() async throws {
        let store = try vault.create(thumbnails: FakeRenderer { Data("thumbnail".utf8) })
        let source = try #require(CGImageSourceCreateWithData(TestMedia.photo(width: 20, height: 10) as CFData, nil))
        let frame = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let photo = try await store.importFile(at: vault.makeSource("a.jpg", length: 10))
        let folder = try await store.createFolder(named: "a", in: nil)
        let video = try await store.importFile(at: vault.makeSource("a.mov", length: 10), into: folder.id)
        try await store.moveToTrash(folder.id)
        for id in [photo.id, folder.id, video.id, FileID()] {
            await #expect(throws: StorageError.itemNotFound) { try await store.setThumbnail(frame, of: id) }
        }
        for id in [photo.id, video.id] { #expect(try await store.thumbnail(of: id) == Data("thumbnail".utf8)) }
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.setThumbnail(frame, of: video.id) }
    }

    // MARK: Folders

    private func image(width: Int, height: Int) throws -> CGImage {
        let source = try #require(
            CGImageSourceCreateWithData(TestMedia.photo(width: width, height: height) as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// The middle of the picture, in the proportions of the icon and never enlarged.
    @Test(arguments: [
        ([2000, 1000], [384, 312]), ([1000, 2000], [384, 312]), ([512, 384], [384, 312]), ([64, 52], [64, 52]),
        ([1, 1], [1, 1]), ([3000, 2], [2, 2]),
    ])
    func folderPictureHasTheShapeOfTheIcon(size: [Int], expected: [Int]) async throws {
        let data = await SystemThumbnailRenderer.folderPicture(of: try image(width: size[0], height: size[1]))
        let picture = try Picture(#require(data))
        #expect(picture.type == "public.jpeg")
        #expect(picture.size == expected)
        if expected[0] > 2 {
            #expect(picture.color(0.25, 0.5) == .red)
            #expect(picture.color(0.75, 0.5) == .blue)
        }
    }

    /// Two thumbnails of the same size in iCloud would tell that the photo is in the folder.
    @Test func folderPictureIsNoCopyOfTheThumbnail() async throws {
        let store = try vault.create()
        let photo = try await store.importFile(at: makeSource("a.jpg", TestMedia.photo(width: 2000, height: 1500)))
        let folder = try await store.createFolder(named: "a", in: nil)
        let thumbnail = try #require(try await store.thumbnail(of: photo.id))
        let source = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try await store.setPicture(image, ofFolder: folder.id)
        let sizes = try vault.query("SELECT length(sealed) FROM thumbnails")
        #expect(sizes.count == 2 && sizes.first != sizes.last)
    }

    @Test func folderPictureIsChosenReplacedAndRemoved() async throws {
        let store = try vault.create()
        let folder = try await store.createFolder(named: "a", in: nil)
        #expect(try await store.thumbnail(of: folder.id) == nil)
        // Nothing to remove, so nothing is sent.
        try await store.setPicture(nil, ofFolder: folder.id)
        #expect(try vault.query("SELECT 1 FROM outbox WHERE kind = 'thumbnail'").isEmpty)

        try await store.setPicture(image(width: 200, height: 200), ofFolder: folder.id)
        let first = try #require(try await store.thumbnail(of: folder.id))
        let other = try await store.createFolder(named: "b", in: nil)
        #expect(try await store.foldersWithPicture(among: [folder.id, other.id, FileID()]) == [folder.id])
        try await store.setPicture(image(width: 100, height: 100), ofFolder: folder.id)
        let second = try #require(try await store.thumbnail(of: folder.id))
        #expect(first != second)
        // The entry does not change.
        #expect(try await store.item(folder.id) == folder)

        try await store.setPicture(nil, ofFolder: folder.id)
        #expect(try await store.thumbnail(of: folder.id) == nil)
        #expect(try await store.foldersWithPicture(among: [folder.id, other.id]).isEmpty)
        await store.close()
        #expect(try await vault.open().thumbnail(of: folder.id) == nil)
        #expect(
            try vault.query("SELECT operation, choice FROM outbox WHERE kind = 'thumbnail'")
                == [[.text("save"), .int(1)]])
    }

    @Test func folderPictureStaysWithTheFolder() async throws {
        let store = try vault.create(thumbnails: FakeRenderer { Data("thumbnail".utf8) })
        let parent = try await store.createFolder(named: "b", in: nil)
        let folder = try await store.createFolder(named: "a", in: nil)
        let photo = try await store.importFile(at: vault.makeSource("a.jpg", length: 10), into: folder.id)
        let image = try image(width: 200, height: 200)
        try await store.setPicture(image, ofFolder: folder.id)
        let picture = try #require(try await store.thumbnail(of: folder.id))

        try await store.moveToTrash(photo.id)
        try await store.deletePermanently(photo.id)
        _ = try await store.move(folder.id, into: parent.id)
        _ = try await store.rename(folder.id, to: "c")
        #expect(try await store.thumbnail(of: folder.id) == picture)
        try await store.moveToTrash(folder.id)
        for image in [image, nil] {
            await #expect(throws: StorageError.itemNotFound) { try await store.setPicture(image, ofFolder: folder.id) }
        }
        _ = try await store.restore(folder.id)
        #expect(try await store.thumbnail(of: folder.id) == picture)

        try await store.moveToTrash(folder.id)
        try await store.deletePermanently(folder.id)
        #expect(try vault.query("SELECT 1 FROM thumbnails").isEmpty)
    }

    @Test func onlyFolderGetsPicture() async throws {
        let store = try vault.create(thumbnails: FakeRenderer { Data("thumbnail".utf8) })
        let image = try image(width: 20, height: 10)
        let photo = try await store.importFile(at: vault.makeSource("a.jpg", length: 10))
        let video = try await store.importFile(at: vault.makeSource("a.mov", length: 10))
        let folder = try await store.createFolder(named: "a", in: nil)
        for id in [photo.id, video.id, FileID()] {
            for image in [image, nil] {
                await #expect(throws: StorageError.itemNotFound) { try await store.setPicture(image, ofFolder: id) }
            }
        }
        await #expect(throws: StorageError.itemNotFound) { try await store.setThumbnail(image, of: folder.id) }
        #expect(try await store.thumbnail(of: photo.id) == Data("thumbnail".utf8))
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.setPicture(image, ofFolder: folder.id) }
    }

    #if os(macOS)
    /// The only exception is the first video a process renders: on macOS 26 the system then stores its compiled programs
    /// for the graphics chip. They are the same to the byte for different videos. Here it is an unrelated black video, so
    /// everything written for the real one after it is found.
    @Test func renderingWritesNoFiles() async throws {
        let page = CGRect(x: 0, y: 0, width: 600, height: 800)
        let paths = [
            try makeSource("a.jpg", TestMedia.photo(width: 4000, height: 3000)),
            try makeSource("a.pdf", TestMedia.pdf(mediaBox: page, cropBox: page)),
            try makeSource("black.mov", await TestMedia.movie(seconds: 2, isBlack: true)),
            try makeSource("a.mov", await TestMedia.movie(seconds: 2)),
        ].map(\.path)
        // In a process of its own, because the system counts what the whole process writes.
        let result = try await #require(
            processExitsWith: .success, observing: [\.standardErrorContent]
        ) { [paths = paths as [String]] in
            try await RenderingWrites.report(rendering: paths)
        }
        let all = RenderingWrites.all(in: result.standardErrorContent)
        #expect(all.map(\.source) == ["a.jpg", "a.pdf", "black.mov", "a.mov", RenderingWrites.control])
        for writes in all {
            switch writes.source {
            case RenderingWrites.control:
                #expect(writes.bytes > 0)
            case "black.mov" where writes.bytes > 0:
                // The number is there when another process uses the same files.
                let programs = /C\/com\.apple\.metal\/[0-9_]+\/(libraries|functions)[0-9]*\.(list|data)/
                let isExpected =
                    !writes.files.isEmpty && writes.files.allSatisfy { $0.path.wholeMatch(of: programs) != nil }
                #expect(isExpected, "Written: \(writes)")
            default:
                #expect(writes.bytes == 0, "Written: \(writes)")
            }
        }
    }
    #endif

    // MARK: Support

    private func makeSource(_ name: String, _ content: Data) throws -> URL {
        let url = try vault.makeSource(name, length: 0)
        try content.write(to: url)
        return url
    }

    /// Imports the content into a new vault and reads the thumbnail back.
    private func thumbnail(of content: Data, named name: String, source: String? = nil) async throws -> Data? {
        let vault = try TestVault()
        let url = try vault.makeSource(source ?? name, length: 0)
        try content.write(to: url)
        let store = try vault.create()
        let entry = try await store.importFile(at: url, named: name)
        return try await store.thumbnail(of: entry.id)
    }
}

struct FakeRenderer: ThumbnailRendering {
    let image: @Sendable () async -> Data?

    func render(_ source: URL, named name: String, kind: EntryKind) async -> Data? { await image() }
}
