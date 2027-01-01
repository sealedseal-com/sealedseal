import Foundation
import Photos
import SealedSealCore
import SealedSealInMemoryVault
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import SealedSealUI

/// The way from the picker of Photos to the vault, through the real `NSItemProvider` and with made-up files.
@Suite(.timeLimit(.minutes(1))) final class PickedPhotoTests {
    private typealias Completion = @Sendable (URL?, Bool, (any Error)?) -> Void

    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private let service = InMemoryVaultService()

    init() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await service.createVault(password: "made-up password")
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeFile(_ name: String, _ content: String = "content") throws -> URL {
        let url = directory.appending(path: name)
        try Data(content.utf8).write(to: url)
        return url
    }

    private func provider(
        _ types: UTType..., name: String? = nil, isInPlace: Bool = false,
        load: @escaping @Sendable (UTType, @escaping Completion) -> Progress?
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        for type in types {
            provider.registerFileRepresentation(
                forTypeIdentifier: type.identifier, fileOptions: isInPlace ? .openInPlace : [], visibility: .all
            ) { load(type, $0) }
        }
        return provider
    }

    private func store(_ photo: PickedPhoto) async throws -> CatalogEntry {
        try await photo.store(in: service, folder: nil) { _ in }
    }

    private func content(of entry: CatalogEntry) async throws -> String? {
        let reader = try await service.openContent(entry.id)
        return String(bytes: try await reader.read(0..<reader.length), encoding: .utf8)
    }

    @Test(arguments: [true, false])
    func originalIsStoredUnderItsName(isInPlace: Bool) async throws {
        // As Photos may call it in place.
        let file = try makeFile("version=1&uuid=made-up&mode=current.heic", "original")
        let wrong = try makeFile("converted.jpeg", "converted")
        let photo = PickedPhoto(
            provider(.heic, .jpeg, name: "IMG_0001", isInPlace: isInPlace) { type, completion in
                completion(type == .heic ? file : wrong, isInPlace, nil)
                return nil
            })
        #expect(photo.name == "IMG_0001")
        let entry = try await store(photo)
        #expect(entry.name == "IMG_0001.heic" && entry.kind == .photo)
        #expect(try await content(of: entry) == "original")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func nameOfSystemIsNeverUsed() throws {
        let day = Date(timeIntervalSince1970: 1_798_800_000)
        let text = day.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let photo = PickedPhoto(provider(.heic) { _, _ in nil })
        let video = PickedPhoto(provider(.quickTimeMovie) { _, _ in nil })
        #expect(photo.savedName(delivered: URL(filePath: "/a/version=1&uuid=b.heic"), on: day) == "Photo \(text).heic")
        #expect(video.savedName(delivered: URL(filePath: "/a/version=1&uuid=b.mov"), on: day) == "Video \(text).mov")
    }

    @Test func stillPhotoIsChosenFromLivePhoto() {
        #expect(PickedPhoto.originalType(of: [.livePhoto, .heic, .quickTimeMovie]) == .heic)
        #expect(PickedPhoto.originalType(of: [.quickTimeMovie, .livePhoto, .heic]) == .heic)
        #expect(PickedPhoto.originalType(of: [.rawImage, .jpeg]) == .rawImage)
        #expect(PickedPhoto.originalType(of: [.mpeg4Movie]) == .mpeg4Movie)
        #expect(PickedPhoto.originalType(of: [.livePhoto]) == nil)
    }

    /// The system makes the copy and must be able to remove it right after the import, also when that fails.
    @Test(arguments: [false, true])
    func copyEndsWithImport(fails: Bool) async throws {
        let source = try makeFile("a.jpeg")
        let hooked = HookedVault(service)
        let copy = Mutex<URL?>(nil)
        await hooked.setOnSource { url in copy.withLock { $0 = url } }
        if fails { await service.setFailure(.diskFull, for: .importFile) }
        let photo = PickedPhoto(
            provider(.jpeg, name: "IMG_1") {
                $1(source, false, nil); return nil
            })
        let result = await Task { try await photo.store(in: hooked, folder: nil) { _ in } }.result
        if fails {
            #expect(throws: VaultError.diskFull) { try result.get() }
        } else {
            #expect(throws: Never.self) { try result.get() }
        }
        let url = try #require(copy.withLock { $0 })
        #expect(url.standardizedFileURL != source.standardizedFileURL)
        while FileManager.default.fileExists(atPath: url.path) { await Task.yield() }
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    /// A video that Photos has to download first.
    @Test func cancellingEndsDownload() async throws {
        let loading = Progress(totalUnitCount: 4)
        let photo = PickedPhoto(provider(.quickTimeMovie) { _, _ in loading })
        let (steps, continuation) = AsyncStream.makeStream(of: ImportStep.self)
        let work = Task { [service] in
            try await photo.store(in: service, folder: nil) { continuation.yield($0) }
        }
        loading.completedUnitCount = 2
        for await step in steps {
            guard case .downloading(let part?) = step else { continue }
            #expect(part > 0 && part < 1)
            break
        }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(loading.isCancelled)
        #expect(try await service.children(of: nil).isEmpty)
    }

    @Test func copyThatWouldFillDiskIsStopped() async throws {
        let loading = Progress(totalUnitCount: 4)
        let free = Mutex(PickedPhoto.reserve + 2)
        let photo = PickedPhoto(
            provider(.quickTimeMovie) { _, _ in loading },
            freeBytes: {
                free.withLock {
                    $0 -= 1
                    return $0
                }
            }, pause: { await Task.yield() })
        await #expect(throws: VaultError.diskFull) { try await store(photo) }
        #expect(loading.isCancelled)
    }

    @Test func videoIsNotAskedForWithoutSpaceButPhotoIs() async throws {
        let file = try makeFile("a.jpeg")
        let video = PickedPhoto(
            provider(.quickTimeMovie) { _, _ in
                Issue.record("Asked for the video")
                return nil
            }, freeBytes: { PickedPhoto.reserve - 1 })
        await #expect(throws: VaultError.diskFull) { try await store(video) }
        let photo = PickedPhoto(
            provider(.jpeg, name: "IMG_1") {
                $1(file, false, nil); return nil
            },
            freeBytes: { PickedPhoto.reserve - 1 }, pause: { await Task.yield() })
        #expect(try await store(photo).name == "IMG_1.jpeg")
    }

    @Test func reasonOfSystemIsToldWithoutItsText() {
        func wrapped(_ domain: String, _ code: Int) -> NSError {
            NSError(
                domain: NSItemProvider.errorDomain, code: -1000,
                userInfo: [NSUnderlyingErrorKey: NSError(domain: domain, code: code)])
        }
        #expect(PickedPhoto.problem(wrapped(NSPOSIXErrorDomain, Int(ENOSPC))) == .diskFull)
        #expect(PickedPhoto.problem(wrapped(NSCocoaErrorDomain, NSFileWriteOutOfSpaceError)) == .diskFull)
        #expect(
            PickedPhoto.problem(wrapped(NSURLErrorDomain, NSURLErrorNotConnectedToInternet)) == .sourceDownloadFailed)
        #expect(
            PickedPhoto.problem(wrapped(PHPhotosErrorDomain, PHPhotosError.networkError.rawValue))
                == .sourceDownloadFailed)
        #expect(PickedPhoto.problem(wrapped("Unknown", 1)) == .sourceUnreadable)
        #expect(PickedPhoto.problem(nil) == .sourceUnreadable)
    }

    @Test func onlyCopiesOfSystemAreRemovedAtStart() throws {
        let inner = directory.appending(path: "TemporaryItems")
        let prefix = ".com.apple.Foundation.NSItemProvider."
        let copies = [directory.appending(path: prefix + "a1B2c3"), inner.appending(path: prefix + "d4E5f6")]
        let others = ["SharedOut", "NSItemProvider.a", ".com.apple.other"].map { directory.appending(path: $0) }
        for folder in copies + others {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("made-up".utf8).write(to: folder.appending(path: "IMG_1.heic"))
        }
        PickedPhoto.removeLeftovers(in: directory)
        #expect(copies.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(others.allSatisfy { FileManager.default.fileExists(atPath: $0.appending(path: "IMG_1.heic").path) })
    }
}
