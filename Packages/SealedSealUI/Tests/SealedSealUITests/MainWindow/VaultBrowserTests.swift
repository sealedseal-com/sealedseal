import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite struct VaultBrowserTests {
    /// Documents (Contracts (2025), lease.pdf), Photos
    private struct Fixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        let documents, contracts, year, photos, lease: FileID
        let events: Events
    }

    @MainActor private final class Events {
        var opened: [String] = []
        var locks = 0
    }

    private func makeFixture() async throws -> Fixture {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        let documents = try await service.createFolder(named: "Documents", in: nil).id
        let contracts = try await service.createFolder(named: "Contracts", in: documents).id
        let year = try await service.createFolder(named: "2025", in: contracts).id
        let photos = try await service.createFolder(named: "Photos", in: nil).id
        let lease = try await service.addFile(named: "lease.pdf", content: Data(count: 10), into: documents).id
        let events = Events()
        let browser = VaultBrowser(
            service: service, onOpenFile: { events.opened.append($0.name) }, onLocked: { events.locks += 1 })
        await browser.reload()
        return Fixture(
            service: service, browser: browser, documents: documents, contracts: contracts, year: year,
            photos: photos, lease: lease, events: events)
    }

    // MARK: Browsing

    @Test func wayBackLeadsOneLevelUp() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        #expect(browser.parentLocation == nil)
        for id in [fixture.documents, fixture.contracts, fixture.year] { await browser.open(id) }
        var visited: [VaultLocation] = []
        while let parent = browser.parentLocation {
            visited.append(parent)
            await browser.go(to: parent)
        }
        #expect(visited == [.folder(fixture.contracts), .folder(fixture.documents), .folder(nil)])
        await browser.go(to: .trash)
        #expect(browser.parentLocation == .folder(nil))
    }

    @Test func treeListsEveryFolderBelowItsParent() async throws {
        let browser = try await makeFixture().browser
        #expect(browser.folders.map(\.entry.name) == ["Documents", "Contracts", "2025", "Photos"])
        #expect(browser.folders.map(\.depth) == [0, 1, 2, 0])
        #expect(browser.folders.map(\.itemCount) == [2, 1, 0, 0])
        #expect(browser.items.map(\.name) == ["Documents", "Photos"])
        #expect(browser.usage == StorageUsage(vaultBytes: 10, localBytes: 10))
    }

    @Test func openingGoesIntoFoldersAndHandsFilesOver() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.open(fixture.documents)
        await browser.open(fixture.lease)
        #expect(browser.location == .folder(fixture.documents))
        #expect(fixture.events.opened == ["lease.pdf"])

        await browser.go(to: .folder(fixture.year))
        #expect(browser.currentFolder?.entry.name == "2025")
        #expect(browser.currentPath.map(\.entry.name) == ["Documents", "Contracts"])
        #expect(browser.isLoaded && browser.items.isEmpty)
    }

    @Test func fasterChoiceOfFolderWins() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        async let first: Void = browser.go(to: .folder(fixture.documents))
        async let second: Void = browser.go(to: .folder(fixture.contracts))
        _ = await (first, second)
        let expected = browser.location == .folder(fixture.contracts) ? ["2025"] : ["Contracts", "lease.pdf"]
        #expect(browser.items.map(\.name) == expected)
    }

    @Test func failedLoadIsReportedAndNotShownAsEmpty() async throws {
        let fixture = try await makeFixture()
        await fixture.service.setFailure(.storage(code: 11), for: .children)
        await fixture.browser.go(to: .folder(fixture.documents))
        #expect(fixture.browser.problem == .vault(.storage(code: 11)))
        #expect(!fixture.browser.isLoaded)
    }

    @Test func folderWithFiveThousandItems() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for group in 0..<50 {
            // Added to small folders and moved: the fake numbers names in time that grows with the folder.
            let folder = try await fixture.service.createFolder(named: "Group", in: nil).id
            for number in 1...100 {
                let name = "\(group * 100 + number).txt"
                let file = try await fixture.service.addFile(named: name, content: Data([1]), into: folder)
                _ = try await fixture.service.move(file.id, into: fixture.photos)
            }
        }
        let start = ContinuousClock.now
        await browser.go(to: .folder(fixture.photos))
        browser.selectAll()
        browser.select(browser.items[0].id)
        browser.moveSelection(by: 10_000, extending: true)
        #expect(browser.items.count == 5000)
        #expect(browser.items.last?.name == "5000.txt")
        #expect(browser.selection.count == 5000)
        await browser.moveToTrash(browser.items.prefix(100).map(\.id))
        #expect(browser.items.count == 4900 && browser.selection.count == 4900)
        await browser.move(browser.items.map(\.id), into: fixture.documents)
        #expect(browser.items.isEmpty)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    // MARK: Selection

    @Test func selectionByMouseAndKeyboard() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for name in ["a.txt", "b.txt", "c.txt", "d.txt"] {
            try await fixture.service.addFile(named: name, content: Data(), into: fixture.photos)
        }
        await browser.go(to: .folder(fixture.photos))
        func names() -> String { browser.selectedItems.map { String($0.name.prefix(1)) }.joined() }
        let ids = browser.items.map(\.id)

        browser.moveSelection(by: 1)
        #expect(names() == "a")
        browser.moveSelection(by: 2)
        #expect(names() == "c")
        browser.moveSelection(by: 1, extending: true)
        #expect(names() == "cd")
        browser.moveSelection(by: -3, extending: true)
        #expect(names() == "abc")
        browser.select(ids[1], .toggle)
        #expect(names() == "ac")
        browser.select(ids[3], .extend)
        #expect(names() == "bcd")
        browser.moveSelection(by: 5)
        #expect(names() == "d")
        await browser.go(to: .folder(nil))
        #expect(browser.selection.isEmpty && browser.cursor == nil)
    }

    // MARK: Actions

    @Test func newFolderIsSelected() async throws {
        let fixture = try await makeFixture()
        await fixture.browser.go(to: .folder(fixture.photos))
        await fixture.browser.createFolder(named: "Summer")
        #expect(fixture.browser.selectedItems.map(\.name) == ["Summer"])
        #expect(fixture.browser.folder(fixture.photos)?.itemCount == 1)

        await fixture.browser.createFolder(named: "a/b")
        #expect(fixture.browser.problem == .vault(.invalidName))
    }

    @Test func renameUpdatesListAndTree() async throws {
        let fixture = try await makeFixture()
        await fixture.browser.rename(fixture.photos, to: "Archive")
        #expect(fixture.browser.items.map(\.name) == ["Archive", "Documents"])
        #expect(fixture.browser.folders.map(\.entry.name) == ["Archive", "Documents", "Contracts", "2025"])
    }

    @Test func moveOffersOnlyValidFoldersAndFollowsOpenFolder() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        #expect(browser.moveDestinations(for: [fixture.contracts]).map(\.entry.name) == ["Documents", "Photos"])
        #expect(browser.moveDestinations(for: [fixture.documents, fixture.photos]).isEmpty)

        await browser.go(to: .folder(fixture.contracts))
        await browser.move([fixture.contracts], into: fixture.photos)
        #expect(browser.location == .folder(fixture.contracts))
        #expect(browser.currentPath.map(\.entry.name) == ["Photos"])

        await browser.move([fixture.photos], into: fixture.contracts)
        #expect(browser.problem == .vault(.wouldCreateCycle))
    }

    @Test func oneFailedMoveDoesNotStopOthers() async throws {
        let fixture = try await makeFixture()
        await fixture.browser.move([fixture.photos, fixture.lease], into: fixture.photos)
        #expect(fixture.browser.problem == .vault(.wouldCreateCycle))
        #expect(try await fixture.service.item(fixture.lease).parentID == fixture.photos)
    }

    @Test func trashingOpenFolderOpensItsParent() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.go(to: .folder(fixture.year))
        await browser.moveToTrash([fixture.contracts])
        #expect(browser.location == .folder(fixture.documents))
        #expect(browser.items.map(\.name) == ["lease.pdf"])
    }

    @Test func trashRestoresAndDeletes() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.moveToTrash([fixture.lease, fixture.photos])
        await browser.go(to: .trash)
        #expect(Set(browser.items.map(\.id)) == [fixture.lease, fixture.photos])
        #expect(!browser.canImport)
        await browser.open(fixture.lease)
        #expect(fixture.events.opened.isEmpty)

        await browser.restore([fixture.lease])
        await browser.deletePermanently([fixture.photos])
        #expect(browser.items.isEmpty && browser.isLoaded && browser.problem == nil)
        #expect(try await fixture.service.item(fixture.lease).trashedAt == nil)
        await #expect(throws: VaultError.itemNotFound) { try await fixture.service.item(fixture.photos) }
    }

    @Test func exportWritesFileAndReportsFailure() async throws {
        let fixture = try await makeFixture()
        let target = FileManager.default.testDirectory.appending(path: "\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: target) }
        await fixture.browser.export(fixture.lease, to: target)
        #expect(try Data(contentsOf: target) == Data(count: 10))
        #expect(!fixture.browser.isExporting && fixture.browser.problem == nil)

        await fixture.service.setFailure(.exportFailed, for: .export)
        await fixture.browser.export(fixture.lease, to: target)
        #expect(fixture.browser.problem == .vault(.exportFailed))
    }

    // MARK: Size on this device

    /// Lets a test decide when a question for the total is answered and when a pause ends.
    private struct UsageFixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        let file: FileID
        let questions, pauses: AsyncStream<CheckedContinuation<Void, Never>>
    }

    private func makeUsageFixture() async throws -> UsageFixture {
        let service = InMemoryVaultService(chunkSize: 10)
        _ = try await service.createVault(password: "made-up password")
        let file = try await service.addFile(named: "a.mov", content: Data(count: 100)).id
        await service.setState(.inCloudOnly, of: file)
        let hooked = HookedVault(service)
        let browser = VaultBrowser(service: hooked, onLocked: {})
        await browser.reload()
        #expect(browser.usage == StorageUsage(vaultBytes: 100, localBytes: 0))
        let (questions, question) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        await hooked.setDuringUsage { await withCheckedContinuation { _ = question.yield($0) } }
        let (pauses, pause) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        browser.pauseUsageUpdates = { duration in
            #expect(duration >= .seconds(1))
            await withCheckedContinuation { _ = pause.yield($0) }
        }
        return UsageFixture(
            service: service, browser: browser, file: file, questions: questions, pauses: pauses)
    }

    /// The answer to the first question is old before it comes, and the changes after it are asked about only once.
    @Test func totalEndsWithLastChange() async throws {
        let fixture = try await makeUsageFixture()
        let browser = fixture.browser
        var questions = fixture.questions.makeAsyncIterator()
        var pauses = fixture.pauses.makeAsyncIterator()
        browser.contentDidMove()
        let first = await questions.next()
        for chunks in 1...7 {
            await fixture.service.setState(.partial(percent: 1), of: fixture.file, localChunks: chunks)
            browser.contentDidMove()
        }
        first?.resume()
        let pause = await pauses.next()
        #expect(browser.usage?.localBytes == 0)
        pause?.resume()
        await questions.next()?.resume()
        await pauses.next()?.resume()
        #expect(browser.usage?.localBytes == 70)
        // Nothing has changed since, so nothing is asked any more.
        await browser.usageUpdates?.value
        #expect(browser.usageUpdates == nil && !browser.isUsageStale)
    }

    /// A question of a load waits for the one that runs, so an older answer never replaces a newer one.
    @Test func totalIsNeverAskedTwiceAtOnce() async throws {
        let fixture = try await makeUsageFixture()
        let browser = fixture.browser
        var questions = fixture.questions.makeAsyncIterator()
        var pauses = fixture.pauses.makeAsyncIterator()
        browser.contentDidMove()
        let first = await questions.next()
        let running = try #require(browser.usageQuery)
        await fixture.service.setState(.onDevice, of: fixture.file)
        let load = Task { await browser.reload() }
        first?.resume()
        let second = await questions.next()
        // The first one has ended before the second began.
        #expect(browser.usageQuery != nil && browser.usageQuery != running)
        #expect(browser.usage?.localBytes == 0)
        second?.resume()
        await load.value
        #expect(browser.usage?.localBytes == 100)
        await pauses.next()?.resume()
        await browser.usageUpdates?.value
    }

    /// The app may be suspended, or the Mac asleep, while the vault counts.
    @Test func totalIsNotOldForLongAfterSuspendedQuestion() async throws {
        let fixture = try await makeUsageFixture()
        let browser = fixture.browser
        var questions = fixture.questions.makeAsyncIterator()
        var time = ContinuousClock.now
        browser.now = { time }
        let (pauses, pause) = AsyncStream<Duration>.makeStream()
        browser.pauseUsageUpdates = { _ = pause.yield($0) }
        var waiting = pauses.makeAsyncIterator()
        for (duration, expected) in [
            (Duration.zero, Duration.seconds(1)), (.milliseconds(500), .seconds(10)), (.seconds(3600), .seconds(30)),
        ] {
            browser.contentDidMove()
            let question = await questions.next()
            time += duration
            question?.resume()
            #expect(await waiting.next() == expected)
            await browser.usageUpdates?.value
        }
    }

    @Test func totalIsDroppedAfterLock() async throws {
        let fixture = try await makeUsageFixture()
        let browser = fixture.browser
        var questions = fixture.questions.makeAsyncIterator()
        var pauses = fixture.pauses.makeAsyncIterator()
        await fixture.service.setState(.onDevice, of: fixture.file)
        browser.contentDidMove()
        let question = await questions.next()
        let updates = try #require(browser.usageUpdates)
        browser.contentDidMove()
        browser.lock()
        question?.resume()
        await pauses.next()?.resume()
        await updates.value
        #expect(browser.usage == nil)
        browser.contentDidMove()
        #expect(browser.usageUpdates == nil)
    }

    // MARK: Lock

    @Test func lockForgetsEverythingOnce() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        browser.lock()
        browser.lock()
        await browser.reload()
        await browser.moveToTrash([fixture.lease])
        #expect(browser.isLocked && browser.items.isEmpty && browser.folders.isEmpty && browser.usage == nil)
        #expect(browser.problem == nil && fixture.events.locks == 1)
    }

    @Test func lockFromElsewhereIsNoticed() async throws {
        let fixture = try await makeFixture()
        await fixture.service.lock()
        await fixture.browser.rename(fixture.photos, to: "Archive")
        #expect(fixture.browser.isLocked && fixture.browser.items.isEmpty)
        #expect(fixture.browser.problem == nil && fixture.events.locks == 1)
    }

    @Test func lockIsNoticedByStatusOfRow() async throws {
        let fixture = try await makeFixture()
        #expect(await fixture.browser.status(of: fixture.photos)?.state == .onDevice)
        await fixture.service.lock()
        #expect(await fixture.browser.status(of: fixture.photos) == nil)
        #expect(fixture.browser.isLocked && fixture.events.locks == 1)
    }
}
