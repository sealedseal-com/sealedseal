import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite struct EmptyTrashTests {
    private struct Fixture {
        let service: InMemoryVaultService
        let hooked: HookedVault
        let browser: VaultBrowser
        let files: [FileID]
    }

    @MainActor private final class Box { var locks = 0 }
    private let box = Box()

    /// The files are in the trash, which is open.
    private func makeFixture(files count: Int) async throws -> Fixture {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        var files: [FileID] = []
        for number in 0..<count {
            let id = try await service.addFile(named: "\(number).txt", content: Data(count: 10), into: nil).id
            try await service.moveToTrash(id)
            files.append(id)
        }
        let hooked = HookedVault(service)
        let browser = VaultBrowser(service: hooked, onLocked: { [box] in box.locks += 1 })
        await browser.go(to: .trash)
        return Fixture(service: service, hooked: hooked, browser: browser, files: files)
    }

    @Test func emptyTrashAsksNothing() async throws {
        let browser = try await makeFixture(files: 0).browser
        #expect(browser.isTrashEmpty && !browser.canEmptyTrash)
        #expect(await browser.trashToEmpty() == nil)
    }

    /// The sidebar offers it also when a folder is open.
    @Test func trashIsEmptiedFromFolder() async throws {
        let fixture = try await makeFixture(files: 3)
        let browser = fixture.browser
        await browser.go(to: .folder(nil))
        #expect(browser.canEmptyTrash)
        let contents = try #require(await browser.trashToEmpty())
        #expect(contents.items.count == 3 && contents.size == 30)
        #expect(browser.usage?.vaultBytes == 30)
        await browser.emptyTrash(contents)
        #expect(browser.isTrashEmpty && !browser.canEmptyTrash && browser.problem == nil)
        #expect(browser.usage?.vaultBytes == 0)
        #expect(browser.location == .folder(nil))
    }

    @Test func changesDuringConfirmationAreRespected() async throws {
        let fixture = try await makeFixture(files: 3)
        let browser = fixture.browser
        let contents = try #require(await browser.trashToEmpty())
        _ = try await fixture.service.restore(fixture.files[0])
        let late = try await fixture.service.addFile(named: "late.txt", content: Data(count: 10), into: nil).id
        try await fixture.service.moveToTrash(late)
        await browser.emptyTrash(contents)
        #expect(browser.items.map(\.id) == [late] && browser.problem == nil)
        #expect(try await fixture.service.children(of: nil).map(\.id) == [fixture.files[0]])
    }

    /// Emptied elsewhere just before the click.
    @Test func trashEmptiedMeanwhileAsksNothing() async throws {
        let fixture = try await makeFixture(files: 1)
        try await fixture.service.deletePermanently(fixture.files[0])
        #expect(await fixture.browser.trashToEmpty() == nil)
        #expect(fixture.browser.items.isEmpty && fixture.browser.isTrashEmpty)
    }

    @Test func manyItemsShowProgress() async throws {
        let fixture = try await makeFixture(files: 2000)
        let browser = fixture.browser
        let contents = try #require(await browser.trashToEmpty())
        let (steps, step) = AsyncStream.makeStream(of: EmptyTrashProgress?.self)
        await fixture.hooked.setBeforeDeletion { _ in
            await MainActor.run {
                #expect(!browser.canEmptyTrash)
                step.yield(browser.emptyTrashProgress)
            }
        }
        await browser.emptyTrash(contents)
        step.finish()
        var finished: [Int?] = []
        for await progress in steps { finished.append(progress?.finished) }
        #expect(finished == stride(from: 0, to: 2000, by: 100).map { $0 })
        #expect(browser.items.isEmpty && browser.emptyTrashProgress == nil)
    }

    @Test func errorLeavesOnlyItsItems() async throws {
        let fixture = try await makeFixture(files: 250)
        let browser = fixture.browser
        let contents = try #require(await browser.trashToEmpty())
        let broken = Set([contents.items[120], contents.items[130]])
        await fixture.hooked.setBeforeDeletion { ids in
            if !broken.isDisjoint(with: ids) { throw VaultError.diskFull }
        }
        await browser.emptyTrash(contents)
        #expect(Set(browser.items.map(\.id)) == broken)
        #expect(browser.problem == .trashNotEmptied(count: 2, .diskFull))
        #expect(browser.canEmptyTrash)
    }

    @Test(arguments: [false, true]) func lockStopsIt(byButton: Bool) async throws {
        let fixture = try await makeFixture(files: 250)
        let (browser, service) = (fixture.browser, fixture.service)
        let contents = try #require(await browser.trashToEmpty())
        let second = contents.items[100]
        await fixture.hooked.setBeforeDeletion { ids in
            guard ids.contains(second) else { return }
            if byButton { await browser.lock() }
            await service.lock()
        }
        await browser.emptyTrash(contents)
        #expect(browser.isLocked && browser.emptyTrashProgress == nil && browser.problem == nil)
        #expect(box.locks == 1)
        try await service.unlock(password: "made-up password")
        #expect(Set(try await service.trash().map(\.id)) == Set(contents.items[100...]))
    }

    @Test func textsAreInBothLanguages() throws {
        let contents = TrashContents(items: [], inside: [])
        let prompt = Prompt.emptyTrash(contents)
        #expect(prompt.isAlert && prompt.isCancelDefault)
        #expect(!Prompt.deletePermanently([]).isCancelDefault)
        #expect(try StringCatalogTests.text(prompt.title, in: "cs") == "Vysypat koš?")
        #expect(try StringCatalogTests.text(.mainWindow("Empty Trash"), in: "cs") == "Vysypat koš")
        let message = try #require(prompt.message)
        #expect(try StringCatalogTests.text(message, in: "cs", count: 3).contains("položky"))
        // With the real number and size, from the compiled catalog or the key.
        #expect(String(localized: message).hasPrefix("0 items ("))
        let problem = BrowserProblem.trashNotEmptied(count: 2, .diskFull)
        #expect(
            try StringCatalogTests.text(problem.title, in: "cs", argument: "2", count: 2) == "V koši zůstaly 2 položky")
        #expect(problem.message == VaultError.diskFull.message)
    }
}
