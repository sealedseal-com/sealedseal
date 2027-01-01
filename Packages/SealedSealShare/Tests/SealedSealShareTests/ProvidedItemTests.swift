import Foundation
import SealedSealCore
import SealedSealDelivery
import SealedSealStorage
import Testing
import UniformTypeIdentifiers

@testable import SealedSealShare

/// The delivery through the real `NSItemProvider`.
@Suite(.timeLimit(.minutes(5))) struct ProvidedItemTests {
    private let place: TestPlace

    init() throws { place = try TestPlace() }

    typealias Completion = @Sendable (URL?, Bool, (any Error)?) -> Void

    private func provider(
        _ type: UTType = .plainText, isInPlace: Bool = false,
        _ load: @escaping @Sendable (@escaping Completion) -> Progress?
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerFileRepresentation(
            forTypeIdentifier: type.identifier, fileOptions: isInPlace ? .openInPlace : [], visibility: .all,
            loadHandler: load)
        return provider
    }

    /// The system deletes the copy after its callback, so it must stay for the whole reading and must not outlive it.
    @Test func copyIsReadInsideCallbackOnly() async throws {
        let source = try place.makeSource("a.txt", "content")
        let item = ProvidedItem(
            provider {
                $0(source, false, nil); return nil
            })
        let read = Box<(url: URL, text: String)?>(nil)
        try await item.withFile { _ in
        } _: { url in
            // As the real reading, on other threads and with pauses.
            for _ in 0..<20 { await Task.yield() }
            try await Task.sleep(for: .milliseconds(50))
            let text = try String(contentsOf: url, encoding: .utf8)
            read.value = (url, text)
        }
        let (url, text) = try #require(read.value)
        #expect(text == "content")
        #expect(url.standardizedFileURL != source.standardizedFileURL)
        // The system removes it after the callback has returned.
        while FileManager.default.fileExists(atPath: url.path) { await Task.yield() }
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    /// Without the permission a file in place cannot be opened, so it comes first and stays until the end.
    @Test func accessCoversWholeReading() async throws {
        let source = try place.makeSource("a.txt")
        let events = Box<[String]>([])
        let access = ScopedAccess(
            start: { _ in
                // Long enough for a reading that does not wait for it to overtake it.
                Thread.sleep(forTimeInterval: 0.2)
                events.change { $0.append("start") }
                return true
            }, stop: { _ in events.change { $0.append("stop") } })
        let item = ProvidedItem(
            provider(isInPlace: true) {
                $0(source, true, nil); return nil
            }, access: access)
        try await item.withFile { _ in
        } _: { _ in
            events.change { $0.append("read") }
            await Task.yield()
            events.change { $0.append("end") }
        }
        #expect(events.value == ["start", "read", "end", "stop"])
    }

    struct NameCase: Sendable {
        let name: String?
        let delivered: String
        let fileExtension: String?
        let expected: String

        init(_ name: String?, _ delivered: String, _ fileExtension: String?, _ expected: String) {
            (self.name, self.delivered) = (name, delivered)
            (self.fileExtension, self.expected) = (fileExtension, expected)
        }
    }

    @Test(arguments: [
        NameCase("Diary.txt", "tmp.txt", "txt", "Diary.txt"),
        // The provider often gives a name without an extension.
        NameCase("IMG_1", "IMG_1.jpg", "jpeg", "IMG_1.jpg"), NameCase("IMG_1", "tmp", "jpeg", "IMG_1.jpeg"),
        NameCase("notes.v2", "tmp.txt", "txt", "notes.v2.txt"),
        // The same type, but the vault knows only one of its extensions.
        NameCase("notes.text", "tmp.txt", "txt", "notes.txt"),
        NameCase("notes.text", "notes.text", "txt", "notes.txt"),
        NameCase("IMG_1.jpe", "tmp.jpg", "jpeg", "IMG_1.jpg"),
        // The content decides, not the name of the original.
        NameCase("IMG_1.HEIC", "tmp.jpeg", "heic", "IMG_1.jpeg"),
        NameCase("IMG_1.JPG", "tmp.jpeg", "jpeg", "IMG_1.JPG"),
        NameCase("IMG_1.JPG", "tmp.png", "png", "IMG_1.png"), NameCase("IMG_1.PNG", "tmp", "png", "IMG_1.PNG"),
        NameCase("IMG_1.hif", "tmp.heif", "heif", "IMG_1.hif"), NameCase("clip.m4v", "tmp", "m4v", "clip.m4v"),
        // Names the vault does not accept.
        NameCase("a/b", "a:b.pdf", "pdf", "a:b.pdf"), NameCase("a\0b.pdf", "tmp.pdf", "pdf", "tmp.pdf"),
    ])
    func savedNameIsFromSheet(test: NameCase) { expectSavedName(test) }

    /// Files without a viewer keep whatever they are called.
    @Test(arguments: [
        NameCase("a.zip", "a.zip", "zip", "a.zip"), NameCase("a.txt", "a.zip", "zip", "a.zip"),
        NameCase("Report", "tmp.docx", "docx", "Report.docx"), NameCase("Report", "tmp", "docx", "Report.docx"),
        NameCase("Report.DOCX", "tmp.docx", "docx", "Report.DOCX"),
        NameCase("backup.tar.gz", "tmp.gz", "gz", "backup.tar.gz"),
        NameCase("notes.v2", "tmp.qqq", "qqq", "notes.v2.qqq"),
        NameCase("a.QQQ", "tmp.qqq", "qqq", "a.QQQ"), NameCase("readme.md", "readme.md", "md", "readme.md"),
        NameCase("Makefile", "Makefile", nil, "Makefile"), NameCase("Makefile", "tmp", nil, "Makefile"),
        NameCase(".gitignore", "tmp", nil, ".gitignore"), NameCase("notes.v2", "tmp", nil, "notes.v2"),
        NameCase(nil, "a.qqq", "qqq", "a.qqq"), NameCase("a/b", "c", nil, "c"),
        NameCase(x(300), "tmp", nil, x(255)), NameCase("a." + x(300), "tmp", nil, "tmp"),
        NameCase(x(300), "tmp.qqq", "qqq", x(251) + ".qqq"),
    ])
    func otherFileKeepsItsName(test: NameCase) { expectSavedName(test) }

    /// Nothing is left without the extension, or nothing was there at all.
    @Test(arguments: [
        NameCase(nil, "tmp.pdf", "pdf", "tmp.pdf"), NameCase(nil, "tmp", "pdf", "tmp.pdf"),
        NameCase("", "tmp.pdf", "pdf", "tmp.pdf"), NameCase(" \n", "tmp.pdf", "pdf", "tmp.pdf"),
        NameCase(".", "tmp.pdf", "pdf", "tmp.pdf"), NameCase("..", "tmp.pdf", "pdf", "tmp.pdf"),
        NameCase(".pdf", "tmp.pdf", "pdf", "tmp.pdf"), NameCase(".pdf", "tmp", "pdf", "tmp.pdf"),
        NameCase(".text", "tmp.txt", "txt", "tmp.txt"), NameCase(" .pdf", "tmp.pdf", "pdf", "tmp.pdf"),
        NameCase("..pdf", "tmp.pdf", "pdf", "tmp.pdf"), NameCase(".jpg", "tmp.pdf", "pdf", "tmp.pdf"),
        NameCase(".hidden", "tmp.txt", "txt", ".hidden.txt"), NameCase(" Diary.txt ", "tmp.txt", "txt", "Diary.txt"),
    ])
    func emptyNameIsReplaced(test: NameCase) { expectSavedName(test) }

    /// The vault accepts 255 bytes in UTF-8. Whole characters are left out, the extension stays.
    @Test(arguments: [
        NameCase(x(251) + ".txt", "tmp.txt", "txt", x(251) + ".txt"),
        NameCase(x(252) + ".txt", "tmp.txt", "txt", x(251) + ".txt"),
        NameCase(x(251), "tmp.txt", "txt", x(251) + ".txt"), NameCase(x(252), "tmp.txt", "txt", x(251) + ".txt"),
        NameCase(x(255), "tmp", "txt", x(251) + ".txt"), NameCase(x(100_000), "tmp", "txt", x(251) + ".txt"),
        NameCase(x(251) + ".text", "tmp.txt", "txt", x(251) + ".txt"),
        // Two bytes, exactly at the limit and over it.
        NameCase(x(249) + "ž.txt", "tmp.txt", "txt", x(249) + "ž.txt"),
        NameCase(x(250) + "ž.txt", "tmp.txt", "txt", x(250) + ".txt"),
        NameCase(x(250) + "ž", "tmp", "txt", x(250) + ".txt"),
        // One character of several scalars, 25 bytes.
        NameCase(x(226) + "👨‍👩‍👧‍👦.txt", "tmp.txt", "txt", x(226) + "👨‍👩‍👧‍👦.txt"),
        NameCase(x(227) + "👨‍👩‍👧‍👦.txt", "tmp.txt", "txt", x(227) + ".txt"),
        // One character that is too long itself.
        NameCase("a" + String(repeating: "\u{301}", count: 200), "tmp.txt", "txt", "tmp.txt"),
        // The delivered name gets an extension too.
        NameCase(nil, x(255), "txt", x(251) + ".txt"),
    ])
    func longNameIsShortened(test: NameCase) {
        expectSavedName(test)
        #expect(test.expected.utf8.count <= 255)
    }

    private static func x(_ count: Int) -> String { String(repeating: "x", count: count) }

    private func expectSavedName(_ test: NameCase) {
        struct Item: SharedItem {
            let name: String?
            let fileExtension: String?
            let isFile = true
            func withFile(
                progress: @escaping @Sendable (Double?) -> Void,
                _ body: @escaping @Sendable (URL) async throws -> Void
            ) async throws {}
        }
        let item = Item(name: test.name, fileExtension: test.fileExtension)
        #expect(item.savedName(delivered: URL(filePath: "/tmp/\(test.delivered)")) == test.expected)
    }

    @Test func extensionIsOfType() {
        let extensions = [
            UTType.jpeg, .heic, .mpeg4Movie, .quickTimeMovie, .pdf, .plainText, .pythonScript, .zip, .data,
        ]
        .map { ProvidedItem(provider($0) { _ in nil }).fileExtension }
        #expect(extensions == ["jpeg", "heic", "mp4", "mov", "pdf", "txt", "py", "zip", nil])
    }

    /// The first type is the closest to the original, unless only the other app understands it.
    @Test func originalIsPreferred() throws {
        let raw = try #require(UTType(filenameExtension: "dng"))
        #expect(ProvidedItem.fileType(of: [raw, .jpeg]) == raw)
        #expect(ProvidedItem.fileType(of: [.gif, .jpeg]) == .gif)
        #expect(ProvidedItem.fileType(of: [.heic, .jpeg]) == .heic)
        #expect(ProvidedItem.fileType(of: [.data, .pdf]) == .pdf)
        #expect(ProvidedItem.fileType(of: [.url, .jpeg]) == .jpeg)
        #expect(ProvidedItem.fileType(of: [.fileURL, .zip]) == .zip)
        #expect(ProvidedItem.fileType(of: [.fileURL, .url]) == .fileURL)
    }

    /// The file itself is read, not a file with its address.
    @Test func fileGivenByAddressIsRead() async throws {
        let source = try place.makeSource("Makefile", "content")
        let provider = NSItemProvider()
        provider.registerObject(source as NSURL, visibility: .all)
        let item = ProvidedItem(provider)
        let read = Box<(name: String, text: String)?>(nil)
        try await item.withFile { _ in
        } _: { url in
            read.value = (item.savedName(delivered: url), try String(contentsOf: url, encoding: .utf8))
        }
        let (name, text) = try #require(read.value)
        #expect(name == "Makefile" && text == "content")
    }

    @Test func errorOfReadingIsPassedOn() async throws {
        let source = try place.makeSource("a.txt")
        let item = ProvidedItem(
            provider {
                $0(source, false, nil); return nil
            })
        await #expect(throws: StorageError.diskFull) {
            try await item.withFile { _ in
            } _: { _ in
                throw StorageError.diskFull
            }
        }
    }

    @Test func failedDeliveryIsUnreadable() async throws {
        let item = ProvidedItem(
            provider {
                $0(nil, false, CocoaError(.fileReadUnknown)); return nil
            })
        await #expect(throws: StorageError.sourceUnreadable) {
            try await item.withFile { _ in
            } _: { _ in
                Issue.record("Nothing was delivered")
            }
        }
    }

    /// For example a video that Photos has to download first.
    @Test func slowDeliveryReportsProgressAndEndsWhenCancelled() async throws {
        let source = try place.makeSource("a.txt")
        let completion = Box<Completion?>(nil)
        let loading = Progress(totalUnitCount: 4)
        let item = ProvidedItem(
            provider {
                completion.value = $0
                return loading
            })
        let parts = Box<[Double]>([])
        let waiting = Task {
            try await item.withFile { part in
                parts.change { $0.append(part ?? -1) }
            } _: { _ in
                Issue.record("Read after the cancellation")
            }
        }
        while completion.value == nil { await Task.yield() }
        loading.completedUnitCount = 2
        while !parts.value.contains(where: { $0 > 0 }) { await Task.yield() }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(loading.isCancelled)
        // The other app answers although nobody waits any more.
        completion.value?(source, false, nil)
    }

    @Test func cancellationWaitsForReading() async throws {
        let source = try place.makeSource("a.txt")
        let item = ProvidedItem(
            provider {
                $0(source, false, nil); return nil
            })
        let started = Gate()
        let hasEnded = Box(false)
        let work = Task {
            try await item.withFile { _ in
            } _: { _ in
                started.open()
                while !Task.isCancelled { await Task.yield() }
                hasEnded.value = true
                throw CancellationError()
            }
        }
        await started.wait()
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(hasEnded.value)
    }

    /// As a screenshot, which often comes without a name.
    @Test(arguments: ["png", "heif", "hif", "webp", "m4v", "gif", "docx", "zip", "qqq"])
    func newerTypesAreDelivered(fileExtension: String) async throws {
        let type = try #require(UTType(filenameExtension: fileExtension))
        let source = try place.makeSource("A.\(fileExtension.uppercased())", "content")
        let item = ProvidedItem(
            provider(type) {
                $0(source, false, nil); return nil
            })
        #expect(item.isFile)
        #expect(item.fileExtension == type.preferredFilenameExtension)
        let read = Box<(kind: EntryKind, text: String)?>(nil)
        try await item.withFile { _ in
        } _: { url in
            let kind = CatalogCipher.kind(forFilename: item.savedName(delivered: url))
            read.value = (kind, try String(contentsOf: url, encoding: .utf8))
        }
        let (kind, text) = try #require(read.value)
        #expect(kind == FileType(forFilename: "a.\(fileExtension)")?.kind ?? .other && text == "content")
    }

    @Test func onlyFilesAreAskedFor() async throws {
        for type in [UTType.utf8PlainText, .folder, .url] {
            let item = ProvidedItem(
                provider(type) { _ in
                    Issue.record("Asked for \(type)")
                    return nil
                })
            #expect(!item.isFile)
            await #expect(throws: StorageError.notARegularFile) {
                try await item.withFile { _ in
                } _: { _ in
                }
            }
        }
    }
}
