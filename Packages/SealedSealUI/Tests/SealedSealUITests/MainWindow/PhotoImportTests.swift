import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Import from Photos with made-up items.
@MainActor @Suite(.timeLimit(.minutes(1))) final class PhotoImportTests {
    /// It gives a made-up file to the vault, after `arriving` if there is any.
    private struct MadeUpPhoto: PhotoToImport {
        typealias Arriving = @Sendable (_ progress: @Sendable (ImportStep) -> Void) async throws -> Void

        let file: URL
        var arriving: Arriving?
        let identifier: String? = nil
        let isLivePhoto = false
        var name: String { file.lastPathComponent }

        func store(
            in service: any VaultService, folder: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
        ) async throws -> CatalogEntry {
            try await arriving?(progress)
            return try await service.importFile(at: file, into: folder, progress: progress)
        }
    }

    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private let service = InMemoryVaultService()
    private var lockCount = 0
    private var unreportedCount = 0
    private var progressCount = 0

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeBrowser() async throws -> VaultBrowser {
        _ = try await service.createVault(password: "made-up password")
        let browser = VaultBrowser(service: service, onLocked: { [unowned self] in lockCount += 1 })
        browser.onUnreportedFiles = { [unowned self] in unreportedCount += $0 }
        browser.onImportProgress = { [unowned self] in progressCount += 1 }
        await browser.reload()
        return browser
    }

    /// Each in a folder of its own, so that names may repeat.
    private func makePhoto(_ name: String, arriving: MadeUpPhoto.Arriving? = nil) throws -> MadeUpPhoto {
        let folder = directory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try Data(repeating: 7, count: 100).write(to: file)
        return MadeUpPhoto(file: file, arriving: arriving)
    }

    /// The second photo never arrives.
    private func makePhotosWithMissing(
        _ onWaiting: @escaping @MainActor @Sendable () -> Void
    ) throws -> [MadeUpPhoto] {
        let missing = try makePhoto("b.jpg") { _ in
            await onWaiting()
            // Ends only with a cancellation.
            try await Task.sleep(for: .seconds(3600))
        }
        return [try makePhoto("a.jpg"), missing, try makePhoto("c.jpg")]
    }

    private func usesNoFile(_ browser: VaultBrowser) -> Bool { browser.filesInUse.wait(timeout: .now()) == .success }

    @Test func photosGoIntoFolderAndUsedNameGetsNumber() async throws {
        let browser = try await makeBrowser()
        let folder = try await service.createFolder(named: "Trip", in: nil).id
        await browser.go(to: .folder(folder))
        let photos = try ["IMG_1.HEIC", "IMG_2.MOV", "IMG_1.HEIC"].map { try makePhoto($0) }
        await browser.importPhotos(photos, into: folder)

        let names = Set(browser.items.map(\.name))
        #expect(names.count == 3 && names.isSuperset(of: ["IMG_1.HEIC", "IMG_2.MOV"]))
        let outcome = try #require(browser.importOutcome)
        #expect(outcome.importedCount == 3 && outcome.failures.isEmpty)
        #expect(!outcome.hasOriginalsToTrash)
        #expect(browser.importProgress == nil)
    }

    @Test func failedPhotoDoesNotStopOthers() async throws {
        let browser = try await makeBrowser()
        let failing = try makePhoto("b.jpg") { _ in throw VaultError.sourceDownloadFailed }
        await browser.importPhotos([try makePhoto("a.jpg"), failing, try makePhoto("c.jpg")], into: nil)
        #expect(browser.items.map(\.name) == ["a.jpg", "c.jpg"])
        #expect(browser.importOutcome?.importedCount == 2)
        #expect(browser.importOutcome?.failures.map(\.fileName) == ["b.jpg"])
        #expect(browser.importOutcome?.failures.map(\.error) == [.sourceDownloadFailed])
    }

    /// Two imports, whose result the user has not confirmed, are one result.
    @Test func undecidedImportsAreCountedTogether() async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.jpg")], into: nil)
        await browser.importPhotos([try makePhoto("b.jpg")], into: nil)
        #expect(browser.importOutcome?.importedCount == 2)
    }

    @Test func arrivalShowsAsDownloadAndHoldsOffLock() async throws {
        let browser = try await makeBrowser()
        let photo = try makePhoto("a.mov") { @MainActor [unowned self] progress in
            #expect(browser.importProgress?.fileName == "a.mov" && progressCount == 0)
            progress(.downloading(0.5))
            for await shown in Observations({ browser.importProgress?.shown }) where shown == 0.5 { break }
            #expect(browser.importProgress?.isDownloading == true)
            #expect(progressCount == 1)
        }
        await browser.importPhotos([photo], into: nil)
        #expect(browser.importOutcome?.importedCount == 1)
    }

    @Test func cancellingKeepsFinishedPhotosAndReportsNothing() async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos(try makePhotosWithMissing { browser.cancelImport() }, into: nil)
        #expect(browser.items.map(\.name) == ["a.jpg"])
        #expect(browser.importOutcome?.importedCount == 1 && browser.importOutcome?.failures.isEmpty == true)
        #expect(browser.importQueue.isEmpty && browser.importProgress == nil)
    }

    /// As when the time in the background runs out.
    @Test func interruptionNamesPhotosThatWereNotImported() async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos(try makePhotosWithMissing { browser.interruptImport() }, into: nil)
        #expect(browser.items.map(\.name) == ["a.jpg"])
        #expect(browser.importOutcome?.failures.map(\.fileName) == ["b.jpg", "c.jpg"])
        #expect(browser.importOutcome?.failures.allSatisfy { $0.error == .importInterrupted } == true)
    }

    @Test func lockEndsImportAndCountsTheRest() async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos(try makePhotosWithMissing { browser.lock() }, into: nil)
        #expect(browser.isLocked && lockCount == 1)
        #expect(browser.importOutcome == nil && browser.importProgress == nil && browser.importQueue.isEmpty)
        #expect(unreportedCount == 2)
        #expect(usesNoFile(browser))
        #expect(try await service.children(of: nil).map(\.name) == ["a.jpg"])
    }

    @Test func photosAndFilesJoinOneImport() async throws {
        let browser = try await makeBrowser()
        let file = try makePhoto("c.pdf").file
        let late = try makePhoto("b.jpg")
        let first = try makePhoto("a.jpg") { _ in
            await browser.importFiles([file], into: nil)
            await browser.importPhotos([late], into: nil)
            #expect(await browser.importProgress?.totalFiles == 3)
        }
        await browser.importPhotos([first], into: nil)
        #expect(browser.importOutcome?.importedCount == 3)
        #expect(browser.importOutcome?.originals.map(\.url) == [file])
    }
}
