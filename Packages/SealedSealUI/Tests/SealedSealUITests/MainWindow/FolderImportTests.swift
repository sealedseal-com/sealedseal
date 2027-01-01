import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Synchronization
import Testing

@testable import SealedSealUI

@MainActor @Suite(.timeLimit(.minutes(5))) final class FolderImportTests {
    private let service = InMemoryVaultService()
    private let hooked: HookedVault
    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private var unreported = 0

    init() throws {
        hooked = HookedVault(service)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeBrowser() async throws -> VaultBrowser {
        _ = try await service.createVault(password: "made-up password")
        let browser = VaultBrowser(service: hooked, onLocked: {})
        browser.onUnreportedFiles = { [unowned self] in unreported = $0 }
        await browser.reload()
        return browser
    }

    /// A path that ends with a slash is an empty folder.
    private func makeFolder(_ name: String, _ paths: [String]) throws -> URL {
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for path in paths {
            let url = folder.appending(path: path)
            let parent = path.hasSuffix("/") ? url : url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if !path.hasSuffix("/") { try Data(path.utf8).write(to: url) }
        }
        return folder
    }

    /// Everything in the vault as paths, a folder with a slash at the end.
    private func tree(_ folder: FileID? = nil, _ prefix: String = "") async throws -> [String] {
        var result: [String] = []
        for entry in try await service.children(of: folder) {
            let path = prefix + entry.name
            if entry.kind == .folder {
                result.append(path + "/")
                result += try await tree(entry.id, path + "/")
            } else {
                result.append(path)
            }
        }
        return result.sorted()
    }

    @Test func structureAndNamesAreKept() async throws {
        let browser = try await makeBrowser()
        let folder = try makeFolder("Trip", ["a.jpg", "Day 1/a.jpg", "Day 1/Evening/Žluťoučký.txt", "Empty/"])
        let target = try await service.createFolder(named: "Target", in: nil)
        await browser.importFolders([folder], into: target.id)

        #expect(
            try await tree() == [
                "Target/", "Target/Trip/", "Target/Trip/Day 1/", "Target/Trip/Day 1/Evening/",
                "Target/Trip/Day 1/Evening/Žluťoučký.txt", "Target/Trip/Day 1/a.jpg", "Target/Trip/Empty/",
                "Target/Trip/a.jpg",
            ])
        #expect(browser.importOutcome?.originals.count == 3 && browser.importOutcome?.failures.isEmpty == true)
        #expect(browser.importProgress == nil && browser.importQueue.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Day 1/a.jpg").path))
    }

    @Test func emptyFolderIsCreated() async throws {
        let browser = try await makeBrowser()
        browser.offersTrash = false
        await browser.importFolders([try makeFolder("Empty", [])], into: nil)
        #expect(try await tree() == ["Empty/"])
        #expect(browser.items.map(\.name) == ["Empty"] && browser.importOutcome == nil)
    }

    @Test func usedNameGetsNumber() async throws {
        let browser = try await makeBrowser()
        let folder = try makeFolder("Trip", ["a.jpg"])
        await browser.importFolders([folder], into: nil)
        await browser.importFolders([folder], into: nil)
        #expect(try await tree() == ["Trip 2/", "Trip 2/a.jpg", "Trip/", "Trip/a.jpg"])
    }

    @Test func whatCannotBeImportedIsReportedWithItsPath() async throws {
        let browser = try await makeBrowser()
        let folder = try makeFolder(
            "Trip", ["a.txt", "b.txt", "Day/b.txt", "Day/Tool.app/Contents/x", "Closed/secret.txt"])
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.appending(path: "Day/b.txt").path)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.appending(path: "Closed").path)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.appending(path: "Closed").path)
        }
        // Leads back to the beginning.
        try files.createSymbolicLink(at: folder.appending(path: "Day/Loop"), withDestinationURL: folder)
        await browser.importFolders([folder], into: nil)

        #expect(try await tree() == ["Trip/", "Trip/Day/", "Trip/a.txt", "Trip/b.txt"])
        let failures = try #require(browser.importOutcome?.failures)
        #expect(
            Dictionary(uniqueKeysWithValues: failures.map { ($0.fileName, $0.error) }) == [
                "Trip/Closed": .sourceUnreadable, "Trip/Day/b.txt": .sourceUnreadable,
                "Trip/Day/Loop": .notARegularFile, "Trip/Day/Tool.app": .notARegularFile,
            ])
    }

    @Test func folderThatCannotBeDownloadedIsReported() async throws {
        let browser = try await makeBrowser()
        let folder = try makeFolder("Trip", ["a.txt", "Cloud/b.txt"])
        browser.listFolder = { url in
            if url.lastPathComponent == "Cloud" { throw VaultError.sourceDownloadFailed }
            return try await OutsideFolder.list(url)
        }
        await browser.importFolders([folder], into: nil)
        #expect(try await tree() == ["Trip/", "Trip/a.txt"])
        #expect(browser.importOutcome?.failures.map(\.fileName) == ["Trip/Cloud"])
        #expect(browser.importOutcome?.failures.map(\.error) == [.sourceDownloadFailed])

        browser.keepOriginals()
        browser.listFolder = { _ in throw VaultError.sourceDownloadFailed }
        await browser.importFolders([folder], into: nil)
        #expect(try await tree() == ["Trip/", "Trip/a.txt"])
        #expect(browser.importOutcome?.failures.map(\.fileName) == ["Trip"])
    }

    @Test func fileThatCannotBeDownloadedIsReported() async throws {
        let browser = try await makeBrowser()
        await hooked.setBeforeImport { [service] number in
            await service.setFailure(number == 2 ? .sourceDownloadFailed : nil, for: .importFile)
        }
        await browser.importFolders([try makeFolder("Trip", ["1.txt", "2.txt", "3.txt"])], into: nil)
        #expect(try await tree() == ["Trip/", "Trip/1.txt", "Trip/3.txt"])
        #expect(browser.importOutcome?.failures.map(\.error) == [.sourceDownloadFailed])
    }

    @Test func folderThatCannotBeCreatedReportsItsFiles() async throws {
        let browser = try await makeBrowser()
        await service.setFailure(.diskFull, for: .change)
        await browser.importFolders([try makeFolder("Trip", ["a.txt", "Day/b.txt", "Empty/"])], into: nil)
        #expect(try await tree().isEmpty)
        #expect(
            browser.importOutcome?.failures.map(\.fileName).sorted() == ["Trip/Day/b.txt", "Trip/Empty", "Trip/a.txt"])
    }

    @Test func progressCountsEverythingInFolder() async throws {
        let browser = try await makeBrowser()
        await hooked.setBeforeImport { @MainActor number in
            #expect(browser.importProgress?.totalFiles == 4)
            #expect(browser.importProgress?.finishedFiles == number - 1)
        }
        let file = directory.appending(path: "last.txt")
        try Data("made up".utf8).write(to: file)
        browser.listFolder = { @MainActor url in
            // Joins the import that is running.
            if url.lastPathComponent == "Trip", browser.importProgress?.finishedFiles == 0 {
                await browser.importFiles([file], into: nil)
            }
            return try await OutsideFolder.list(url)
        }
        await browser.importFolders([try makeFolder("Trip", ["1.txt", "2.txt", "Day/3.txt"])], into: nil)
        #expect(try await tree() == ["Trip/", "Trip/1.txt", "Trip/2.txt", "Trip/Day/", "Trip/Day/3.txt", "last.txt"])
    }

    @Test func cancelledImportKeepsFinishedFiles() async throws {
        let browser = try await makeBrowser()
        await hooked.setBeforeImport { number in
            if number == 3 { await browser.cancelImport() }
        }
        let folder = try makeFolder("Trip", ["1.txt", "2/a.txt", "2/b.txt", "3/c.txt"])
        await browser.importFolders([folder], into: nil)
        #expect(try await tree() == ["Trip/", "Trip/1.txt", "Trip/2/", "Trip/2/a.txt"])
        #expect(browser.importOutcome?.originals.count == 2 && browser.importOutcome?.failures.isEmpty == true)
        #expect(browser.importProgress == nil && browser.importQueue.isEmpty)
    }

    /// Also when the reading has just ended.
    @Test(arguments: [true, false]) func cancelWhileFolderIsReadLeavesNothing(isListed: Bool) async throws {
        let browser = try await makeBrowser()
        browser.listFolder = { url in
            await browser.cancelImport()
            if !isListed { try await Task.sleep(for: .seconds(600)) }
            return [OutsideFolder.Item(url: url.appending(path: "a.txt"), kind: .file)]
        }
        await browser.importFolders([try makeFolder("Trip", ["a.txt"])], into: nil)
        #expect(try await tree().isEmpty)
        #expect(browser.importOutcome == nil && browser.importProgress == nil && browser.importQueue.isEmpty)
    }

    /// The app must not be suspended during a coordinated read, so the time in the background is needed until its end.
    @Test func cancelledListingWaitsForItsRead() async throws {
        let folder = try makeFolder("Trip", ["a.txt"])
        let hasEnded = Mutex(false)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let listing = Task {
            try await OutsideFolder.list(
                folder,
                with: { _, isCancelled in
                    start.yield()
                    // On a thread of its own, not one of the cooperative pool.
                    while !isCancelled() { Thread.sleep(forTimeInterval: 0.005) }
                    Thread.sleep(forTimeInterval: 0.1)
                    hasEnded.withLock { $0 = true }
                    throw CancellationError()
                })
        }
        for await _ in started { break }
        listing.cancel()
        await #expect(throws: CancellationError.self) { try await listing.value }
        #expect(hasEnded.withLock { $0 })
    }

    @Test func cancelledListingReadsNothing() async throws {
        let folder = try makeFolder("Trip", ["a.txt"])
        let listing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await OutsideFolder.list(folder)
        }
        await #expect(throws: CancellationError.self) { try await listing.value }
    }

    /// The time in the background ran out.
    @Test func interruptedImportReportsTheRest() async throws {
        let browser = try await makeBrowser()
        await hooked.setBeforeImport { number in
            if number == 2 { await browser.interruptImport() }
        }
        let folder = try makeFolder("Trip", ["1.txt", "2.txt", "3/a.txt", "3/b.txt", "4/"])
        await browser.importFolders([folder], into: nil)
        #expect(try await tree() == ["Trip/", "Trip/1.txt"])
        let failures = try #require(browser.importOutcome?.failures)
        #expect(failures.map(\.fileName) == ["Trip/2.txt", "Trip/3/a.txt", "Trip/3/b.txt", "Trip/4"])
        #expect(failures.allSatisfy { $0.error == .importInterrupted })
    }

    @Test func lockCountsEveryFileInFolder() async throws {
        let browser = try await makeBrowser()
        var counts: [Int] = []
        browser.onUnreportedFiles = { counts.append($0) }
        await hooked.setBeforeImport { number in
            if number == 2 { await browser.lock() }
        }
        let folder = try makeFolder("Trip", ["1.txt", "2.txt", "3/a.txt", "3/b.txt"])
        await browser.importFolders([folder], into: nil)
        // First what was waiting, then the file that was being imported.
        #expect(counts == [2, 1])
        #expect(browser.importOutcome == nil && browser.importProgress == nil && browser.importQueue.isEmpty)
    }

    @Test func largeFolderIsImportedWhole() async throws {
        let browser = try await makeBrowser()
        let paths = (0..<400).map { "\($0 % 20)/\($0 % 4)/\($0).txt" }
        await browser.importFolders([try makeFolder("Trip", paths)], into: nil)
        let files = try await tree().filter { !$0.hasSuffix("/") }
        #expect(Set(files) == Set(paths.map { "Trip/\($0)" }))
        #expect(browser.importOutcome?.originals.count == 400)
    }

    /// Only the import of a folder takes folders.
    @Test func importOfFilesStillRefusesFolder() async throws {
        let browser = try await makeBrowser()
        await browser.importFiles([try makeFolder("Trip", ["a.txt"])], into: nil)
        #expect(try await tree().isEmpty)
        #expect(browser.importOutcome?.failures.map(\.error) == [.notARegularFile])
    }
}
