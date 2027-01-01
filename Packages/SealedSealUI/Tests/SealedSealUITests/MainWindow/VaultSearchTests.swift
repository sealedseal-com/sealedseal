import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The search by name in the whole vault.
@MainActor @Suite struct VaultSearchTests {
    /// Documents (Contracts (Ředitel.pdf), plan.txt), Photos (b.jpg, a.jpg), plan.pdf
    private struct Fixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        let documents, contracts, photos, director: FileID
    }

    private func makeFixture() async throws -> Fixture {
        let service = InMemoryVaultService(password: "made up")
        try await service.unlock(password: "made up")
        let documents = try await service.createFolder(named: "Documents", in: nil).id
        let contracts = try await service.createFolder(named: "Contracts", in: documents).id
        let photos = try await service.createFolder(named: "Photos", in: nil).id
        let director = try await service.addFile(named: "Ředitel.pdf", content: Data([1]), into: contracts).id
        try await service.addFile(named: "plan.txt", content: Data([1]), into: documents)
        try await service.addFile(named: "plan.pdf", content: Data([1]), into: nil)
        for name in ["b.jpg", "a.jpg"] { try await service.addFile(named: name, content: Data([1]), into: photos) }
        let browser = VaultBrowser(service: service, onOpenFile: { _ in }, onLocked: {})
        await browser.reload()
        return Fixture(
            service: service, browser: browser, documents: documents, contracts: contracts, photos: photos,
            director: director)
    }

    /// Types the text and waits for the index, which only the first letter needs.
    private func names(_ text: String, in browser: VaultBrowser) async -> [String]? {
        browser.search(for: text)
        await browser.indexing?.value
        return browser.isShowingResults ? browser.items.map(\.name) : nil
    }

    // MARK: Matching

    @Test(arguments: [
        ("reditel", "Ředitel.pdf"), ("ŘEDITEL", "r\u{30C}editel.txt"), ("zlutoucky kun", "Kůň žluťoučký.jpg"),
        ("  2025   smlouva ", "smlouva-2025.pdf"), ("o'brien", "O’Brien.txt"), ("a–b", "A-B.txt"), ("e\u{301}t", "Été"),
        (".PDF", "a.pdf"), ("한", "\u{1112}\u{1161}\u{11AB}.txt"),
    ])
    func findsPartOfName(text: String, name: String) async throws {
        #expect(try await isFound(text, in: name))
    }

    @Test(arguments: [("smlouva 2024", "smlouva-2025.pdf"), ("planb", "plan b.txt"), ("plan", "pla.txt")])
    func everyWordHasToBeThere(text: String, name: String) async throws {
        #expect(try await !isFound(text, in: name))
    }

    private func isFound(_ text: String, in name: String) async throws -> Bool {
        let index = try #require(await NameIndex.make(of: [PlacedEntry(entry: Self.file(name), parent: nil)]))
        return !index.entries(with: NameIndex.words(in: text)).isEmpty
    }

    private static func file(_ name: String) -> CatalogEntry {
        CatalogEntry(
            id: FileID(), parentID: nil, name: name, kind: .other, layout: nil, createdAt: .now, modifiedAt: .now)
    }

    // MARK: Results

    @Test func findsItemsInAllFolders() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.go(to: .folder(fixture.photos))
        #expect(await names("reditel", in: browser) == ["Ředitel.pdf"])
        #expect(browser.folderNames(above: fixture.director) == ["Documents", "Contracts"])
        #expect(!browser.canImport && !browser.isShowing(.folder(fixture.photos)))
        // Folders first.
        #expect(await names("p", in: browser) == ["Photos", "a.jpg", "b.jpg", "plan.pdf", "plan.txt", "Ředitel.pdf"])
        #expect(browser.folderNames(above: fixture.photos) == [])
        #expect(await names("plan pdf", in: browser) == ["plan.pdf"])
    }

    @Test func emptyTextAndCancelReturnToTheFolder() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.go(to: .folder(fixture.photos))
        browser.openSearch()
        browser.visibleItems = [browser.items[1].id]
        let place = browser.items[1].id
        #expect(await names(" ", in: browser) == nil)
        #expect(await names("nowhere", in: browser) == [])
        let title = try #require(browser.resultsTitle)
        #expect(try StringCatalogTests.text(title, in: "cs") == "Nic nenalezeno")
        #expect(await names("", in: browser) == nil)
        #expect(browser.search.isOpen)
        #expect(browser.scrollRequest == ScrollRequest(id: place, isAtTop: true))

        browser.scrollRequest = nil
        _ = await names("plan", in: browser)
        browser.selectAll()
        browser.endSearch()
        #expect(browser.location == .folder(fixture.photos) && browser.items.map(\.name) == ["a.jpg", "b.jpg"])
        #expect(browser.scrollRequest == ScrollRequest(id: place, isAtTop: true))
        #expect(browser.selection.isEmpty && !browser.search.isOpen && browser.search.index == nil)
    }

    @Test func trashIsNotSearched() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        // Also what is in a folder in the trash.
        await browser.moveToTrash([fixture.documents])
        #expect(await names("reditel", in: browser) == [])
        #expect(await names("plan", in: browser) == ["plan.pdf"])
        await browser.go(to: .trash)
        #expect(!browser.isShowingResults)
        browser.openSearch()
        #expect(await names("plan", in: browser) == nil)
        #expect(!browser.search.isOpen && browser.search.text.isEmpty)
    }

    @Test func numberOfResultsIsSaid() async throws {
        let browser = try await makeFixture().browser
        #expect(browser.resultsTitle == nil)
        _ = await names("plan", in: browser)
        let title = try #require(browser.resultsTitle)
        #expect(try StringCatalogTests.text(title, in: "cs", argument: "2", count: 2) == "2 výsledky")
        #expect(try StringCatalogTests.text(title, in: "en", argument: "2", count: 2) == "2 results")
    }

    // MARK: Order

    @Test func resultsFollowTheChosenOrder() async throws {
        let service = InMemoryVaultService(password: "made up")
        try await service.unlock(password: "made up")
        let inner = try await service.createFolder(named: "x-folder", in: nil).id
        _ = try await service.createFolder(named: "a-folder x", in: inner)
        for (name, size, parent) in [("x1.txt", 30, nil), ("x2.pdf", 10, inner), ("x10.txt", 20, inner)] {
            try await service.addFile(named: name, content: Data(count: size), into: parent)
        }
        let defaults = MemoryDefaults()
        let browser = VaultBrowser(service: service, defaults: defaults, onLocked: {})
        await browser.reload()
        browser.sort(by: .size)
        let folders = ["a-folder x", "x-folder"]
        #expect(await names("x", in: browser) == folders + ["x1.txt", "x10.txt", "x2.pdf"])
        // Also while the results are shown, with the selection.
        let chosen = browser.items[2].id
        browser.select(chosen)
        browser.sort(by: .size)
        #expect(browser.items.map(\.name) == folders + ["x2.pdf", "x10.txt", "x1.txt"])
        #expect(browser.selection == [chosen] && browser.isShowingResults)
        browser.sort(by: .name)
        browser.sort(by: .name)
        #expect(browser.items.map(\.name) == folders.reversed() + ["x10.txt", "x2.pdf", "x1.txt"])
        // After a change from another device and back in the folder.
        try await service.addFile(named: "x3.txt", content: Data(count: 1), into: inner)
        await browser.reload()
        #expect(browser.items.map(\.name) == folders.reversed() + ["x10.txt", "x3.txt", "x2.pdf", "x1.txt"])
        browser.endSearch()
        #expect(browser.items.map(\.name) == ["x-folder", "x1.txt"])
    }

    // MARK: Changes during the search

    @Test func resultsFollowChangesFromAnotherDevice() async throws {
        let fixture = try await makeFixture()
        let (service, browser) = (fixture.service, fixture.browser)
        #expect(await names("plan", in: browser) == ["plan.pdf", "plan.txt"])
        let (pdf, txt) = (browser.items[0].id, browser.items[1].id)
        browser.selectAll()

        _ = try await service.move(pdf, into: fixture.contracts)
        await browser.reload()
        #expect(browser.folderNames(above: pdf) == ["Documents", "Contracts"])
        _ = try await service.rename(txt, to: "Plan B.txt")
        _ = try await service.rename(fixture.director, to: "planner.pdf")
        await browser.reload()
        #expect(browser.items.map(\.name) == ["Plan B.txt", "plan.pdf", "planner.pdf"])
        #expect(browser.selection == [pdf, txt])
        _ = try await service.rename(pdf, to: "other.pdf")
        try await service.moveToTrash(txt)
        await browser.reload()
        #expect(browser.items.map(\.name) == ["planner.pdf"])
        #expect(browser.selection.isEmpty && browser.isShowingResults)
    }

    @Test func textTypedDuringLoadIsFoundInTheNewState() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        let hooked = HookedVault(fixture.service)
        let other = VaultBrowser(service: hooked, onLocked: {})
        await other.reload()
        try await fixture.service.addFile(named: "plan-new.txt", content: Data([1]))
        // The tree is read, but the load is not finished.
        await hooked.setDuringUsage { @MainActor in other.search(for: "plan") }
        await other.reload()
        await other.indexing?.value
        #expect(other.items.map(\.name) == ["plan-new.txt", "plan.pdf", "plan.txt"])
        #expect(browser.search.results == nil)
    }

    @Test func actionsWorkOnResults() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        _ = await names("plan", in: browser)
        await browser.rename(browser.items[1].id, to: "plan-b.txt")
        #expect(browser.items.map(\.name) == ["plan-b.txt", "plan.pdf"])
        await browser.move(browser.items.map(\.id), into: fixture.photos)
        #expect(browser.items.allSatisfy { browser.folderNames(above: $0.id) == ["Photos"] })
        browser.startSelecting(with: browser.items[0].id)
        #expect(browser.isSelecting && browser.selectedItems.map(\.name) == ["plan-b.txt"])
        await browser.moveToTrash(browser.selectedItems.map(\.id))
        #expect(browser.items.map(\.name) == ["plan.pdf"])
    }

    // MARK: Leaving the results

    @Test func openingFolderEndsTheSearch() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        browser.openSearch()
        _ = await names("contracts", in: browser)
        await browser.open(fixture.contracts)
        #expect(browser.location == .folder(fixture.contracts) && browser.items.map(\.name) == ["Ředitel.pdf"])
        #expect(!browser.search.isOpen && browser.search.text.isEmpty && browser.scrollRequest == nil)
    }

    @Test func showInFolderGoesToThePlaceOfTheItem() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        _ = await names("reditel", in: browser)
        await browser.showInFolder(fixture.director)
        #expect(browser.location == .folder(fixture.contracts) && !browser.isShowingResults)
        #expect(browser.selection == [fixture.director])
        #expect(browser.scrollRequest == ScrollRequest(id: fixture.director))

        // Deleted meanwhile on another device.
        _ = await names("a.jpg", in: browser)
        let photo = browser.items[0].id
        try await fixture.service.moveToTrash(photo)
        await browser.showInFolder(photo)
        #expect(browser.location == .folder(fixture.photos) && browser.selection.isEmpty)
    }

    @Test func lockWipesEverything() async throws {
        let browser = try await makeFixture().browser
        browser.openSearch()
        _ = await names("plan", in: browser)
        browser.lock()
        #expect(browser.search.text.isEmpty && browser.search.results == nil && browser.search.index == nil)
        #expect(browser.items.isEmpty && browser.tree.isEmpty && !browser.search.isOpen)
        #expect(await names("plan", in: browser) == nil)
    }

    @Test func lockDuringTheFirstSearchLeavesNothing() async throws {
        let browser = try await makeFixture().browser
        browser.search(for: "plan")
        browser.lock()
        await browser.indexing?.value
        #expect(browser.search.index == nil && browser.items.isEmpty)
    }

    @Test func viewerGoesThroughTheResults() async throws {
        let fixture = try await makeFixture()
        try await fixture.service.addFile(named: "c.jpg", content: Data([1]), into: fixture.documents)
        try await fixture.service.addFile(named: "d.jpg", content: Data([1]), into: fixture.documents)
        let model = AppModel(service: fixture.service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { return #expect(Bool(false)) }
        unlock.password = "made up"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { return #expect(Bool(false)) }
        await browser.reload()
        #expect(await names("jpg", in: browser)?.count == 4)
        await browser.open(browser.items[1].id)
        let viewer = try #require(model.viewer)
        #expect(viewer.folderName != nil)
        #expect([-1, 0, 1, 2].map { viewer.photo(by: $0)?.name } == ["a.jpg", "b.jpg", "c.jpg", "d.jpg"])
        viewer.leave()
        #expect(browser.search.text == "jpg" && browser.items.count == 4)
        await model.lock()
        #expect(browser.search.text.isEmpty && browser.search.results == nil)
    }

    // MARK: Large vault

    @Test func tenThousandItems() async throws {
        let service = InMemoryVaultService(password: "made up")
        try await service.unlock(password: "made up")
        let hooked = HookedVault(service)
        let words = ["Smlouva", "Předávací protokol", "Dovolená", "Účtenka", "Ředitel"]
        let items = (0..<10_000).map { Self.file("\(words[$0 % 5]) \(($0 * 7919) % 10_000) – kopie.pdf") }
        await hooked.setMadeUpItems(items, thumbnail: Data())
        let browser = VaultBrowser(service: hooked, defaults: MemoryDefaults(), onLocked: {})
        await browser.reload()
        let clock = ContinuousClock()
        let first = await clock.measure { _ = await names("p", in: browser) }
        #expect(browser.items.count == 10_000)
        var slowest = Duration.zero
        for criterion in ItemOrder.Criterion.allCases {
            browser.sort(by: criterion)
            for text in ["pr", "pro", "prot", "proto", "protokol", "protokol 99", "k", "ko", ""] {
                slowest = max(slowest, clock.measure { browser.search(for: text) })
            }
        }
        print("10,000 items: index \(first), slowest key \(slowest)")
        // The machine of the CI may be busy; usually it is much less.
        #expect(slowest < .milliseconds(250))
        #expect(await names("reditel 9999", in: browser)?.count == items.count { $0.name.hasPrefix("Ředitel 9999") })
    }
}
