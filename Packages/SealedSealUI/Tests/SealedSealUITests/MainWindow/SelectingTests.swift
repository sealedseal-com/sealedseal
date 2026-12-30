import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Selecting several items by touch.
@MainActor @Suite struct SelectingTests {
    private struct Fixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        let folder, inner: FileID
        let files: [FileID]
        let opened: Opened

        @MainActor var selected: Set<FileID> { browser.selection }
    }

    @MainActor private final class Opened { var names: [String] = [] }

    /// The open folder "Contracts" has the folder "2025" and three files.
    private func makeFixture() async throws -> Fixture {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        await service.setSynchronized(true)
        let folder = try await service.createFolder(named: "Contracts", in: nil).id
        let inner = try await service.createFolder(named: "2025", in: folder).id
        var files: [FileID] = []
        for name in ["a.txt", "b.txt", "c.txt"] {
            files.append(try await service.addFile(named: name, content: Data("made up".utf8), into: folder).id)
        }
        let opened = Opened()
        let browser = VaultBrowser(service: service, onOpenFile: { opened.names.append($0.name) }, onLocked: {})
        await browser.go(to: .folder(folder))
        return Fixture(service: service, browser: browser, folder: folder, inner: inner, files: files, opened: opened)
    }

    // MARK: The mode

    @Test func tapsSelectOnlyInMode() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        #expect(!browser.selectByTap(files[0]) && browser.selection.isEmpty)
        browser.startSelecting()
        #expect(browser.isSelecting && browser.selection.isEmpty)
        for id in [files[0], fixture.inner, files[2]] { #expect(browser.selectByTap(id)) }
        #expect(browser.selection == [files[0], fixture.inner, files[2]])
        #expect(browser.selectByTap(files[0]))
        #expect(browser.selection == [fixture.inner, files[2]])
        browser.selectAll()
        #expect(browser.selection.count == 4)
        #expect(fixture.opened.names.isEmpty && browser.location == .folder(fixture.folder))
        browser.endSelecting()
        #expect(!browser.isSelecting && browser.selection.isEmpty && !browser.selectByTap(files[0]))
    }

    @Test func menuOfItemSelectsIt() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        // Something may be selected already, such as a new folder.
        browser.select(fixture.inner)
        browser.startSelecting(with: files[1])
        #expect(browser.isSelecting && browser.selection == [files[1]])
        #expect(browser.selectByTap(files[2]) && browser.selection == [files[1], files[2]])
    }

    @Test func tapInTrashSelectsOneItemWithoutMode() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        await browser.moveToTrash(files)
        await browser.go(to: .trash)
        for id in files { #expect(browser.selectByTap(id) && browser.selection == [id]) }
        browser.startSelecting()
        #expect(browser.selectByTap(files[0]) && browser.selection == [files[0], files[2]])
    }

    @Test func emptyFolderHasNothingToSelect() async throws {
        let fixture = try await makeFixture()
        await fixture.browser.go(to: .folder(fixture.inner))
        fixture.browser.startSelecting()
        #expect(!fixture.browser.isSelecting)
    }

    @Test func anotherFolderEndsMode() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for location in [VaultLocation.folder(nil), .folder(fixture.folder), .trash] {
            browser.startSelecting()
            browser.selectAll()
            // The same folder again, for example by a tap in the sidebar.
            await browser.go(to: browser.location)
            #expect(browser.isSelecting && browser.selection.count == browser.items.count)
            await browser.go(to: location)
            #expect(!browser.isSelecting && browser.selection.isEmpty)
        }
    }

    /// The parent opens, and the selected files may have been moved right there.
    @Test func removalOfOpenFolderEndsMode() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        browser.startSelecting(with: fixture.files[0])
        _ = try await fixture.service.move(fixture.files[0], into: nil)
        try await fixture.service.moveToTrash(fixture.folder)
        await browser.reload()
        #expect(browser.location == .folder(nil) && browser.items.map(\.id) == [fixture.files[0]])
        #expect(!browser.isSelecting && browser.selection.isEmpty)
    }

    @Test func lockEndsMode() async throws {
        let browser = try await makeFixture().browser
        browser.startSelecting()
        browser.selectAll()
        browser.lock()
        #expect(!browser.isSelecting && browser.selection.isEmpty)
        browser.startSelecting()
        #expect(!browser.isSelecting)
    }

    @Test func itemRemovedElsewhereLeavesSelection() async throws {
        let fixture = try await makeFixture()
        fixture.browser.startSelecting()
        fixture.browser.selectAll()
        try await fixture.service.moveToTrash(fixture.files[1])
        await fixture.browser.reload()
        #expect(fixture.browser.isSelecting)
        #expect(fixture.selected == [fixture.inner, fixture.files[0], fixture.files[2]])
    }

    // MARK: Actions

    @Test func selectedItemsMove() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        browser.startSelecting()
        for id in files.prefix(2) { _ = browser.selectByTap(id) }
        await browser.move(browser.selectedItems.map(\.id), into: fixture.inner)
        #expect(browser.problem == nil && browser.isSelecting && browser.selection.isEmpty)
        #expect(Set(browser.items.map(\.id)) == [fixture.inner, files[2]])
        #expect(try await fixture.service.children(of: fixture.inner).count == 2)
    }

    @Test func selectedItemsGetMode() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        browser.startSelecting()
        browser.selectAll()
        await browser.setMode(.alwaysOffline, of: browser.selectedItems.map(\.id))
        // The items are still there, so they stay selected for the next action.
        #expect(browser.selection.count == 4)
        await browser.loadSelectedStatuses()
        #expect(browser.modeChoice(for: browser.selectedItems)?.mode == .alwaysOffline)
    }

    @Test func selectedItemsGoToTrashAndBack() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        browser.startSelecting()
        browser.selectAll()
        await browser.moveToTrash(browser.selectedItems.map(\.id))
        #expect(browser.items.isEmpty && browser.selection.isEmpty)

        await browser.go(to: .trash)
        browser.startSelecting()
        for id in files.prefix(2) { _ = browser.selectByTap(id) }
        await browser.restore(browser.selectedItems.map(\.id))
        #expect(Set(browser.items.map(\.id)) == [fixture.inner, files[2]] && browser.isSelecting)
        browser.selectAll()
        await browser.deletePermanently(browser.selectedItems.map(\.id))
        #expect(browser.items.isEmpty && browser.problem == nil)
        #expect(Set(try await fixture.service.children(of: fixture.folder).map(\.id)) == Set(files.prefix(2)))
    }

    @Test func numberIsInBothLanguages() throws {
        let text = LocalizedStringResource.mainWindow("\(12) selected")
        #expect(try StringCatalogTests.text(text, in: "cs", argument: "12") == "Vybráno: 12")
        #expect(try StringCatalogTests.text(text, in: "en", argument: "12") == "12 selected")
    }
}
