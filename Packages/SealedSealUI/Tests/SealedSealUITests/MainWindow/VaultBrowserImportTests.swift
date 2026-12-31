import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite final class VaultBrowserImportTests {
    private let service: InMemoryVaultService
    private let hooked: HookedVault
    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private var locks = 0
    /// Moving to the Trash is replaced by a move to this folder, so that tests leave the real Trash alone.
    private var fakeTrash: URL { directory.appending(path: "trash") }

    init() throws {
        service = InMemoryVaultService()
        hooked = HookedVault(service)
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeBrowser() async throws -> VaultBrowser {
        _ = try await service.createVault(password: "made-up password")
        let trash = fakeTrash
        let browser = VaultBrowser(
            service: hooked,
            trashOriginal: {
                try FileManager.default.moveItem(at: $0, to: trash.appending(path: $0.lastPathComponent))
            },
            onOpenFile: { _ in }, onLocked: { [unowned self] in locks += 1 })
        await browser.reload()
        return browser
    }

    private func makeFile(_ name: String, size: Int = 100) throws -> URL {
        let url = directory.appending(path: name)
        try Data(repeating: 7, count: size).write(to: url)
        return url
    }

    /// A folder that looks like a file, which cannot be imported.
    private func makeApp(_ name: String) throws -> URL {
        let url = directory.appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    @Test func mixedImportKeepsGoingAndNamesFailures() async throws {
        let browser = try await makeBrowser()
        let files = try [makeFile("a.pdf"), makeApp("Tool.app"), makeFile("b.docx")]
        let missing = directory.appending(path: "missing.jpg")
        await browser.importFiles(files + [missing], into: nil)

        #expect(browser.items.map(\.name) == ["a.pdf", "b.docx"])
        #expect(browser.importProgress == nil)
        let outcome = try #require(browser.importOutcome)
        #expect(outcome.originals.map(\.url.lastPathComponent) == ["a.pdf", "b.docx"])
        #expect(outcome.failures.map(\.fileName) == ["Tool.app", "missing.jpg"])
        #expect(outcome.failures.map(\.error) == [.notARegularFile, .sourceUnreadable])
    }

    /// The list is loaded only at the end of the whole import.
    @Test func totalGrowsWithEveryImportedFile() async throws {
        let browser = try await makeBrowser()
        browser.pauseUsageUpdates = { _ in await Task.yield() }
        let files = try ["a.pdf", "b.txt", "c.txt"].map { try makeFile($0) }
        let revision = browser.revision
        await hooked.setBeforeImport { @MainActor number in
            let expected = Int64((number - 1) * 100)
            for await isDone in Observations({ browser.usage?.localBytes == expected }) where isDone { break }
            #expect(browser.revision == revision)
        }
        await browser.importFiles(files, into: nil)
        #expect(browser.usage == StorageUsage(vaultBytes: 300, localBytes: 300))
    }

    @Test func originalsStayUnlessUserDecidesOtherwise() async throws {
        let browser = try await makeBrowser()
        let file = try makeFile("a.pdf")
        await browser.importFiles([file], into: nil)
        #expect(exists(file))
        browser.keepOriginals()
        #expect(browser.importOutcome == nil && exists(file))
    }

    @Test func onlyImportedAndUnchangedOriginalsAreTrashed() async throws {
        let browser = try await makeBrowser()
        let imported = try makeFile("a.pdf")
        let changed = try makeFile("b.pdf")
        let refused = try makeApp("c.app")
        await browser.importFiles([imported, changed, refused], into: nil)
        try Data(repeating: 8, count: 200).write(to: changed)
        await browser.moveOriginalsToTrash()

        #expect(!exists(imported) && exists(fakeTrash.appending(path: "a.pdf")))
        #expect(exists(changed) && exists(refused))
        #expect(browser.problem == .originalsKept(count: 1))
        #expect(browser.importOutcome == nil)
    }

    /// The download of a file from the cloud changes it, which must not look like a change by the user.
    @Test func originalChangedByItsDownloadIsTrashed() async throws {
        let browser = try await makeBrowser()
        let file = try makeFile("a.pdf")
        await hooked.setBeforeImport { _ in
            #expect(throws: Never.self) { try Data(repeating: 7, count: 300).write(to: file, options: .atomic) }
        }
        await browser.importFiles([file], into: nil)
        await browser.moveOriginalsToTrash()
        #expect(!exists(file) && browser.problem == nil)
    }

    @Test func failedImportLeavesOriginalAndNothingInVault() async throws {
        let browser = try await makeBrowser()
        await service.setFailure(.diskFull, for: .importFile)
        let file = try makeFile("a.pdf")
        await browser.importFiles([file], into: nil)
        #expect(browser.importOutcome?.failures.map(\.error) == [.diskFull])
        #expect(browser.importOutcome?.originals.isEmpty == true)
        await browser.moveOriginalsToTrash()
        #expect(exists(file) && browser.items.isEmpty && browser.problem == nil)
    }

    @Test func filesAddedDuringImportJoinIt() async throws {
        let browser = try await makeBrowser()
        let folder = try await service.createFolder(named: "Folder", in: nil).id
        let first = try makeFile("a.pdf")
        let second = try makeFile("b.pdf")
        await hooked.setBeforeImport { number in
            guard number == 1 else { return }
            await browser.importFiles([second], into: folder)
            #expect(await browser.importProgress?.totalFiles == 2)
        }
        await browser.importFiles([first], into: nil)
        #expect(browser.importOutcome?.originals.count == 2)
        #expect(try await service.children(of: folder).map(\.name) == ["b.pdf"])
    }

    @Test func undecidedImportIsKeptWhenAnotherOneEnds() async throws {
        let browser = try await makeBrowser()
        let files = try [makeFile("a.pdf"), makeApp("b.app"), makeFile("c.pdf")]
        await browser.importFiles(Array(files[...1]), into: nil)
        await browser.importFiles([files[2]], into: nil)
        #expect(browser.importOutcome?.originals.map(\.url) == [files[0], files[2]])
        #expect(browser.importOutcome?.failures.map(\.fileName) == ["b.app"])
    }

    @Test func cancelledImportKeepsFinishedFiles() async throws {
        let browser = try await makeBrowser()
        let files = try (1...5).map { try makeFile("\($0).txt") }
        await hooked.setBeforeImport { number in
            if number == 3 { await browser.cancelImport() }
        }
        await browser.importFiles(files, into: nil)
        #expect(browser.items.map(\.name) == ["1.txt", "2.txt"])
        #expect(browser.importOutcome?.originals.count == browser.items.count)
        #expect(browser.importOutcome?.failures.isEmpty == true && browser.importProgress == nil)
    }

    @Test func lockEndsImportWithoutQuestion() async throws {
        let browser = try await makeBrowser()
        let files = try (1...5).map { try makeFile("\($0).txt") }
        await hooked.setBeforeImport { [service] number in
            if number == 3 { await service.lock() }
        }
        await browser.importFiles(files, into: nil)
        #expect(browser.isLocked && browser.importOutcome == nil && browser.importProgress == nil)
        #expect(browser.problem == nil && locks == 1)
        #expect(files.allSatisfy(exists))
    }

    @Test func downloadHasItsOwnProgress() {
        var progress = ImportProgress(fileName: "a.pdf", finishedFiles: 1, totalFiles: 4, fraction: 0)
        #expect(progress.shown == 0.25 && !progress.isDownloading)
        progress.advance(to: .downloading(nil))
        #expect(progress.shown == nil && progress.isDownloading)
        progress.advance(to: .downloading(0.6))
        // Late reports.
        progress.advance(to: .downloading(0.4))
        progress.advance(to: .downloading(nil))
        #expect(progress.shown == 0.6 && progress.isDownloading)
        progress.advance(to: .encrypting(0.5))
        progress.advance(to: .downloading(0.9))
        progress.advance(to: .encrypting(0.25))
        #expect(progress.shown == 0.375 && !progress.isDownloading)
        progress.finishFile()
        #expect(progress.shown == 0.5 && !progress.isDownloading)
    }

    @Test func overallProgressCountsFinishedFiles() {
        let progress = ImportProgress(fileName: "a.pdf", finishedFiles: 1, totalFiles: 4, fraction: 0.5)
        #expect(progress.overall == 0.375)
    }
}
