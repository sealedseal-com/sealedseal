import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Synchronization
import Testing

@testable import SealedSealUI

/// Folders and files imported together on the Mac, and what then happens to the originals.
@MainActor @Suite(.timeLimit(.minutes(5))) final class FolderOriginalsTests {
    private let service = InMemoryVaultService()
    private let hooked: HookedVault
    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    /// Stands for the Trash, so that tests leave the real one alone.
    private var fakeTrash: URL { directory.appending(path: "trash") }

    init() throws {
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
            }, onLocked: {})
        await browser.reload()
        return browser
    }

    private func write(_ path: String) throws {
        let url = directory.appending(path: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.utf8).write(to: url)
    }

    /// The folder "Trip" with these files.
    private func makeTrip(_ paths: String...) throws -> URL {
        for path in paths { try write("Trip/\(path)") }
        return directory.appending(path: "Trip")
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: path).path)
    }

    private var trashed: [String] {
        get throws { try FileManager.default.contentsOfDirectory(atPath: fakeTrash.path).sorted() }
    }

    private func tree(_ folder: FileID? = nil, _ prefix: String = "") async throws -> [String] {
        var result: [String] = []
        for entry in try await service.children(of: folder) {
            let path = prefix + entry.name
            result.append(entry.kind == .folder ? path + "/" : path)
            if entry.kind == .folder { result += try await tree(entry.id, path + "/") }
        }
        return result.sorted()
    }

    // MARK: Import

    @Test(arguments: [true, false]) func droppedFoldersAndFilesAreImported(isIntoFolder: Bool) async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip("a.jpg", "Day/Evening/b.txt")
        try write("Other/c.txt")
        try write("d.txt")
        let urls = [trip, directory.appending(path: "d.txt"), directory.appending(path: "Other")]
        let target = isIntoFolder ? try await service.createFolder(named: "Target", in: nil).id : nil
        #expect(browser.takeDrop(urls.map { NSItemProvider(object: $0 as NSURL) }, into: target))
        for await isDone in Observations({ browser.importOutcome != nil }) where isDone { break }

        #expect(
            try await tree(target) == [
                "Other/", "Other/c.txt", "Trip/", "Trip/Day/", "Trip/Day/Evening/", "Trip/Day/Evening/b.txt",
                "Trip/a.jpg", "d.txt",
            ])
        #expect(browser.importOutcome?.failures.isEmpty == true && browser.problem == nil)
        #expect(browser.importOutcome?.hasOriginalsToTrash == true)
    }

    @Test func linksAndAppsChosenDirectlyAreNotReadAsFolders() async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip("a.txt")
        try write("Tool.app/Contents/x")
        let link = directory.appending(path: "Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: trip)
        await browser.importItems([directory.appending(path: "Tool.app"), link], into: nil)
        #expect(try await tree().isEmpty)
        #expect(browser.importOutcome?.failures.map(\.error) == [.notARegularFile, .notARegularFile])
        #expect(browser.importOutcome?.hasOriginalsToTrash == false)
    }

    @Test func finderSettingsAreLeftOutEverywhere() async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip(".DS_Store", "a.txt", ".hidden", "Day/.DS_Store", "Day/b.txt", "Only/.DS_Store")
        await hooked.setBeforeImport { @MainActor _ in #expect(browser.importProgress?.totalFiles == 4) }
        await browser.importItems([trip], into: nil)
        #expect(
            try await tree() == ["Trip/", "Trip/.hidden", "Trip/Day/", "Trip/Day/b.txt", "Trip/Only/", "Trip/a.txt"])
        #expect(browser.importOutcome?.originals.count == 3 && browser.importOutcome?.failures.isEmpty == true)
        // Finder may also write it later.
        try write("Trip/Day/Evening.txt")
        try FileManager.default.removeItem(at: trip.appending(path: "Day/Evening.txt"))
        try Data("new".utf8).write(to: trip.appending(path: "Day/.DS_Store"))
        await browser.moveOriginalsToTrash()
        #expect(try trashed == ["Trip"] && browser.problem == nil)
    }

    /// Nothing but the file of Finder may be left out without a word.
    @Test func onlyFileOfFinderIsLeftOut() async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip(".DS_Store/a.txt", ".ds_store.txt")
        try write(".DS_Store")
        await browser.importItems([trip, directory.appending(path: ".DS_Store")], into: nil)
        #expect(
            try await tree() == [".DS_Store", "Trip/", "Trip/.DS_Store/", "Trip/.DS_Store/a.txt", "Trip/.ds_store.txt"])
    }

    // MARK: Offer of the Trash

    @Test func wholeFolderMovesAtOnce() async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip("a.txt", "Day/b.txt")
        try write("c.txt")
        await browser.importItems([trip, directory.appending(path: "c.txt")], into: nil)
        #expect(browser.importOutcome?.folders.map(\.state) == [.complete])
        #expect(exists("Trip/a.txt") && exists("c.txt"))
        await browser.moveOriginalsToTrash()
        #expect(try trashed == ["Trip", "c.txt"])
        #expect(exists("trash/Trip/Day/b.txt") && browser.problem == nil && browser.importOutcome == nil)
    }

    @Test func emptyFolderIsOfferedToo() async throws {
        let browser = try await makeBrowser()
        try FileManager.default.createDirectory(
            at: directory.appending(path: "Empty"), withIntermediateDirectories: true)
        await browser.importItems([directory.appending(path: "Empty")], into: nil)
        #expect(browser.importOutcome?.hasOriginalsToTrash == true)
        await browser.moveOriginalsToTrash()
        #expect(try trashed == ["Empty"])
    }

    /// What was chosen twice is already in the Trash with its folder.
    @Test func partsChosenWithTheirFolderAreNotReported() async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip("a.txt", "Day/b.txt")
        await browser.importItems([trip.appending(path: "a.txt"), trip.appending(path: "Day"), trip], into: nil)
        await browser.moveOriginalsToTrash()
        #expect(try trashed == ["Trip"] && browser.problem == nil)
    }

    enum Obstacle: CaseIterable, Sendable {
        case failure, link, app, unreadableFolder, cancel, addedFile, unreadableLater
    }

    @Test(arguments: Obstacle.allCases) func incompleteFolderIsNotOffered(_ obstacle: Obstacle) async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip("1.txt", "2/a.txt", "3.txt")
        try write("other.txt")
        let listings = Mutex(0)
        switch obstacle {
        case .failure:
            await hooked.setBeforeImport { [service] number in
                await service.setFailure(number == 2 ? .diskFull : nil, for: .importFile)
            }
        case .link:
            try FileManager.default.createSymbolicLink(
                at: trip.appending(path: "2/link"), withDestinationURL: trip.appending(path: "1.txt"))
        case .app: try write("Trip/Tool.app/Contents/x")
        case .unreadableFolder:
            browser.listFolder = { url in
                if url.lastPathComponent == "2" { throw VaultError.sourceUnreadable }
                return try await OutsideFolder.list(url)
            }
        case .cancel:
            await hooked.setBeforeImport { number in
                if number == 3 { await browser.cancelImport() }
            }
        case .addedFile:
            await hooked.setBeforeImport { [directory] number in
                guard number == 3 else { return }
                #expect(throws: Never.self) {
                    try Data("new".utf8).write(to: directory.appending(path: "Trip/2/new.txt"))
                }
            }
        case .unreadableLater:
            browser.listFolder = { url in
                // The first reading takes two, for the folder and its subfolder.
                let number = listings.withLock { count in
                    count += 1
                    return count
                }
                if number > 2 { throw VaultError.sourceDownloadFailed }
                return try await OutsideFolder.list(url)
            }
        }
        // First the file, so that there is something to ask about.
        await browser.importItems([directory.appending(path: "other.txt")], into: nil)
        await hooked.restartCounting()
        await browser.importItems([trip], into: nil)

        let isChange = obstacle == .addedFile || obstacle == .unreadableLater
        let outcome = try #require(browser.importOutcome)
        #expect(outcome.folders.map(\.state) == [isChange ? .changed : .incomplete])
        #expect(outcome.failures.isEmpty == (isChange || obstacle == .cancel))
        await browser.moveOriginalsToTrash()
        #expect(try trashed == ["other.txt"])
        #expect(exists("Trip/1.txt") && exists("Trip/2/a.txt") && exists("Trip/3.txt") && browser.problem == nil)
    }

    enum Change: CaseIterable, Sendable { case added, addedFolder, changed, removed, becameFolder }

    /// Between the question and the answer.
    @Test(arguments: Change.allCases) func folderChangedAfterQuestionStays(_ change: Change) async throws {
        let browser = try await makeBrowser()
        let trip = try makeTrip("a.txt", "Day/b.txt")
        await browser.importItems([trip], into: nil)
        #expect(browser.importOutcome?.hasOriginalsToTrash == true)
        let file = trip.appending(path: "Day/b.txt")
        switch change {
        case .added: try write("Trip/Day/new.txt")
        case .addedFolder:
            try FileManager.default.createDirectory(
                at: trip.appending(path: "Day/New"), withIntermediateDirectories: true)
        case .changed: try Data("something longer than before".utf8).write(to: file)
        case .removed: try FileManager.default.removeItem(at: file)
        case .becameFolder:
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        }
        await browser.moveOriginalsToTrash()
        #expect(try trashed.isEmpty)
        #expect(exists("Trip/a.txt") && browser.problem == .originalsKept(count: 1))
    }

    // MARK: The reading at the end

    /// Calls the action when the folder is read for the second time.
    private func onSecondReading(
        of browser: VaultBrowser, _ action: @escaping @MainActor @Sendable () async -> Void
    ) {
        let count = Mutex(0)
        browser.listFolder = { url in
            let number = count.withLock { count in
                count += 1
                return count
            }
            if number == 2 { await action() }
            try Task.checkCancellation()
            return try await OutsideFolder.list(url)
        }
    }

    @Test func cancelDuringSecondReadingKeepsFolder() async throws {
        let browser = try await makeBrowser()
        onSecondReading(of: browser) { browser.cancelImport() }
        await browser.importItems([try makeTrip("a.txt")], into: nil)
        #expect(browser.importOutcome?.folders.map(\.state) == [.cancelled])
        #expect(browser.importOutcome?.hasOriginalsToTrash == false && browser.importProgress == nil)
        #expect(try await tree() == ["Trip/", "Trip/a.txt"])
    }

    @Test func cancelStopsReadingOfAllFolders() async throws {
        let browser = try await makeBrowser()
        try write("Other/b.txt")
        let listings = Mutex<[String]>([])
        browser.listFolder = { url in
            let count = listings.withLock { names in
                names.append(url.lastPathComponent)
                return names.count
            }
            if count == 3 { await browser.cancelImport() }
            return try await OutsideFolder.list(url)
        }
        await browser.importItems([try makeTrip("a.txt"), directory.appending(path: "Other")], into: nil)
        #expect(listings.withLock { $0 } == ["Trip", "Other", "Trip"])
        #expect(browser.importOutcome?.folders.map(\.state) == [.cancelled, .cancelled])
        #expect(try await tree() == ["Other/", "Other/b.txt", "Trip/", "Trip/a.txt"])
    }

    /// Nothing was stored but the folder, and the user is still told why it stays.
    @Test func emptyFolderThatChangedIsReported() async throws {
        let browser = try await makeBrowser()
        try FileManager.default.createDirectory(
            at: directory.appending(path: "Trip"), withIntermediateDirectories: true)
        onSecondReading(of: browser) { [unowned self] in
            #expect(throws: Never.self) { try write("Trip/new.txt") }
        }
        await browser.importItems([directory.appending(path: "Trip")], into: nil)
        let outcome = try #require(browser.importOutcome)
        #expect(outcome.folders.map(\.state) == [.changed] && !outcome.hasOriginalsToTrash)
    }

    @Test func filesAddedDuringSecondReadingAreImported() async throws {
        let browser = try await makeBrowser()
        try write("late.txt")
        let late = directory.appending(path: "late.txt")
        onSecondReading(of: browser) { await browser.importItems([late], into: nil) }
        await browser.importItems([try makeTrip("a.txt")], into: nil)
        #expect(try await tree() == ["Trip/", "Trip/a.txt", "late.txt"])
        #expect(browser.importOutcome?.originals.count == 2)
        #expect(browser.importOutcome?.folders.map(\.state) == [.complete] && browser.importQueue.isEmpty)
    }

    @Test func lockDuringSecondReadingEndsWithoutQuestion() async throws {
        let browser = try await makeBrowser()
        onSecondReading(of: browser) { browser.lock() }
        await browser.importItems([try makeTrip("a.txt")], into: nil)
        #expect(browser.importOutcome == nil && browser.importProgress == nil && exists("Trip/a.txt"))
    }

    /// iPhone and iPad.
    @Test func withoutTrashFolderIsReadOnce() async throws {
        let browser = try await makeBrowser()
        browser.offersTrash = false
        onSecondReading(of: browser) { Issue.record("read again") }
        await browser.importFolders([try makeTrip("a.txt")], into: nil)
        #expect(browser.importOutcome?.originals.count == 1)
        #expect(browser.importOutcome?.folders.isEmpty == true && browser.importOutcome?.hasOriginalsToTrash == false)
    }
}
