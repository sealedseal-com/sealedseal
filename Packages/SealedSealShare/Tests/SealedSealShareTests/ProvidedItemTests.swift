import Foundation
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
        NameCase("IMG_1.jpe", "tmp.jpg", "jpeg", "IMG_1.jpg"), NameCase("Diary.txt ", "tmp.txt", "txt", "Diary.txt"),
        // The content decides, not the name of the original.
        NameCase("IMG_1.HEIC", "tmp.jpeg", "heic", "IMG_1.jpeg"),
        NameCase("IMG_1.JPG", "tmp.jpeg", "jpeg", "IMG_1.JPG"),
        // The vault does not accept such names.
        NameCase("a/b", "a:b.pdf", "pdf", "a:b.pdf"), NameCase(" ", "tmp.pdf", "pdf", "tmp.pdf"),
        NameCase(nil, "tmp", "pdf", "tmp.pdf"),
        NameCase(String(repeating: "x", count: 254), "tmp.pdf", "pdf", "tmp.pdf"),
        // Not supported whatever it is called.
        NameCase("a.zip", "a.zip", nil, "a.zip"),
    ])
    func savedNameIsFromSheet(test: NameCase) {
        struct Item: SharedItem {
            let name: String?
            let fileExtension: String?
            let isSupported = true
            func withFile(
                progress: @escaping @Sendable (Double?) -> Void,
                _ body: @escaping @Sendable (URL) async throws -> Void
            ) async throws {}
        }
        let item = Item(name: test.name, fileExtension: test.fileExtension)
        #expect(item.savedName(delivered: URL(filePath: "/tmp/\(test.delivered)")) == test.expected)
    }

    @Test func extensionIsOfAcceptedType() {
        let extensions = [UTType.jpeg, .heic, .mpeg4Movie, .quickTimeMovie, .pdf, .utf8PlainText, .pythonScript, .zip]
            .map { ProvidedItem(provider($0) { _ in nil }).fileExtension }
        #expect(extensions == ["jpeg", "heic", "mp4", "mov", "pdf", "txt", nil, nil])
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

    @Test func onlySupportedTypesAreAskedFor() async throws {
        for type in [UTType.jpeg, .heic, .mpeg4Movie, .quickTimeMovie, .pdf, .plainText] {
            #expect(ProvidedItem(provider(type) { _ in nil }).isSupported)
        }
        for type in [UTType.zip, .png, .folder, .url] {
            let item = ProvidedItem(
                provider(type) { _ in
                    Issue.record("Asked for \(type)")
                    return nil
                })
            #expect(!item.isSupported)
            await #expect(throws: StorageError.unsupportedType) {
                try await item.withFile { _ in
                } _: { _ in
                }
            }
        }
    }
}
