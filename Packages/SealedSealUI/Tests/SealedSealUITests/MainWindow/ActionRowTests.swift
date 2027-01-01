#if os(macOS)
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The row with the actions under the header on the Mac, and selecting by clicks.
@MainActor @Suite struct ActionRowTests {
    private struct Fixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        let folder: FileID
        let files: [FileID]
    }

    private static let folderItems: [ActionBar.Item] = [.select, .move, .keep, .moveToTrash, .more, .sort]
    private static let trashItems: [ActionBar.Item] = [.select, .restore, .deletePermanently, .emptyTrash]

    /// The top level has a folder and three files, in this order.
    private func makeFixture(isSynchronized: Bool = true) async throws -> Fixture {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        await service.setSynchronized(isSynchronized)
        let folder = try await service.createFolder(named: "Contracts", in: nil).id
        var files: [FileID] = []
        for name in ["a.txt", "b.txt", "c.txt"] {
            files.append(try await service.addFile(named: name, content: Data("made up".utf8), into: nil).id)
        }
        let browser = VaultBrowser(service: service, onOpenFile: { _ in }, onLocked: {})
        await browser.reload()
        return Fixture(service: service, browser: browser, folder: folder, files: files)
    }

    private func select(_ ids: [FileID], in browser: VaultBrowser) async {
        browser.clearSelection()
        for id in ids { browser.select(id, .toggle) }
        await browser.loadSelectedStatuses()
    }

    /// The same list as the menu "…" of the header had and the context menu has.
    private func menu(_ browser: VaultBrowser) -> Set<ItemAction> {
        browser.itemActions(
            for: browser.selectedItems, canShareOut: false, isInTrash: browser.location == .trash, isTouch: false)
    }

    // MARK: What it offers

    @Test func actionsInFolderFollowSelection() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        #expect(ActionBar(rowFor: browser).items == Self.folderItems)
        #expect(ActionBar(rowFor: browser).disabled == [.move, .keep, .moveToTrash, .more])
        await select([fixture.files[0]], in: browser)
        #expect(ActionBar(rowFor: browser).items == Self.folderItems)
        #expect(ActionBar(rowFor: browser).disabled.isEmpty)
        #expect(ActionBar(rowFor: browser).more.itemActions == [.open, .rename, .export])
        await select([fixture.folder], in: browser)
        #expect(ActionBar(rowFor: browser).more.itemActions == [.open, .rename, .choosePicture])
        await select(fixture.files, in: browser)
        #expect(ActionBar(rowFor: browser).items == Self.folderItems)
        // Nothing is left for it.
        #expect(ActionBar(rowFor: browser).disabled == [.more])
    }

    @Test func trashHasItsOwnActions() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.go(to: .trash)
        #expect(ActionBar(rowFor: browser).items == Self.trashItems)
        #expect(ActionBar(rowFor: browser).disabled == Set(Self.trashItems))
        await browser.moveToTrash(fixture.files)
        await browser.reload()
        #expect(ActionBar(rowFor: browser).disabled == [.restore, .deletePermanently])
        for ids in [[fixture.files[0]], fixture.files] {
            await select(ids, in: browser)
            #expect(ActionBar(rowFor: browser).items == Self.trashItems && ActionBar(rowFor: browser).disabled.isEmpty)
            #expect(ActionBar(rowFor: browser).more.isEmpty)
        }
    }

    @Test func resultsHaveTheSameActions() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        browser.search(for: "t")
        await browser.indexing?.value
        #expect(browser.isShowingResults)
        #expect(ActionBar(rowFor: browser).items == Self.folderItems)
        #expect(ActionBar(rowFor: browser).disabled == [.move, .keep, .moveToTrash, .more])
        await select([fixture.files[0]], in: browser)
        #expect(ActionBar(rowFor: browser).disabled.isEmpty)
        #expect(ActionBar(rowFor: browser).more.itemActions == [.open, .showInFolder, .rename, .export])
        browser.search(for: "nothing like this")
        #expect(browser.items.isEmpty && ActionBar(rowFor: browser).disabled.contains(.select))
    }

    @Test func withoutSyncThereIsNoChoiceOfContent() async throws {
        let browser = try await makeFixture(isSynchronized: false).browser
        #expect(ActionBar(rowFor: browser).items == [.select, .move, .moveToTrash, .more, .sort])
    }

    /// Each is either in the row or in More, also while selecting.
    @Test func everyActionOfOldMenuIsReachable() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await fixture.service.setState(.waitingForWiFi, of: fixture.files[0])
        await browser.reload()
        for isSelecting in [false, true] {
            if isSelecting { browser.startSelecting() }
            for ids in [[fixture.files[0]], [fixture.folder], fixture.files] {
                await select(ids, in: browser)
                let bar = ActionBar(rowFor: browser)
                let inRow: Set<ItemAction> = [.move, .chooseMode, .moveToTrash]
                #expect(
                    menu(browser).isSuperset(of: inRow) && bar.disabled.isDisjoint(with: [.move, .keep, .moveToTrash]))
                #expect(bar.more.itemActions == menu(browser).subtracting(inRow))
                #expect(menu(browser).contains(.export) == (ids == [fixture.files[0]]))
                #expect(menu(browser).contains(.uploadOverCellular) == ids.contains(fixture.files[0]))
            }
        }
    }

    // MARK: Selecting by clicks

    @Test func clicksWithoutModeStay() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        #expect(!browser.selectByClick(files[0], .replace, count: 1) && browser.selection == [files[0]])
        #expect(!browser.selectByClick(files[1], .replace, count: 1) && browser.selection == [files[1]])
        #expect(!browser.selectByClick(files[2], .toggle, count: 1) && browser.selection == [files[1], files[2]])
        #expect(!browser.selectByClick(files[0], .extend, count: 1) && browser.selection == Set(files))
        #expect(!browser.selectByClick(fixture.folder, .replace, count: 1))
        // Everything between replaces what was selected before.
        #expect(!browser.selectByClick(files[0], .extend, count: 1) && browser.selection == [fixture.folder, files[0]])
        #expect(browser.selectByClick(files[0], .replace, count: 2) && browser.selection == [files[0]])
    }

    @Test func clicksInModeAddAndRemove() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        browser.select(files[0])
        browser.startSelecting()
        // What was selected stays.
        #expect(ActionBar(rowFor: browser).items.first == .done && browser.selection == [files[0]])
        #expect(!browser.selectByClick(files[2], .replace, count: 1) && browser.selection == [files[0], files[2]])
        #expect(!browser.selectByClick(files[0], .replace, count: 1) && browser.selection == [files[2]])
        // A double click is two clicks and opens nothing.
        #expect(
            !browser.selectByClick(files[1], .replace, count: 1) && !browser.selectByClick(files[1], .replace, count: 2)
        )
        #expect(browser.selection == [files[2]])
        #expect(!browser.selectByClick(fixture.folder, .toggle, count: 1))
        // Shift never takes anything away.
        #expect(!browser.selectByClick(files[0], .extend, count: 1))
        #expect(browser.selection == [fixture.folder, files[0], files[2]])
        browser.endSelecting()
        #expect(!browser.isSelecting && browser.selection.isEmpty && ActionBar(rowFor: browser).items.first == .select)
    }

    /// Also when an action has taken away all items.
    @Test func doneIsNeverDisabled() async throws {
        let browser = try await makeFixture().browser
        browser.startSelecting()
        browser.selectAll()
        #expect(browser.selection.count == 4)
        await browser.moveToTrash(browser.selectedItems.map(\.id))
        #expect(browser.items.isEmpty && browser.isSelecting && ActionBar(rowFor: browser).isEnabled(.done))
    }

    /// The header offers New Folder also while selecting.
    @Test func newFolderKeepsWhatIsSelected() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        browser.startSelecting()
        for id in fixture.files { _ = browser.selectByClick(id, .replace, count: 1) }
        await browser.createFolder(named: "New")
        #expect(browser.items.count == 5 && browser.selection == Set(fixture.files))
        browser.endSelecting()
        await browser.createFolder(named: "Newer")
        #expect(browser.selectedItems.map(\.name) == ["Newer"])
    }

    @Test func escapeEndsSelectingBeforeSearch() async throws {
        let browser = try await makeFixture().browser
        browser.search(for: "txt")
        await browser.indexing?.value
        browser.startSelecting()
        browser.cancelByEscape()
        #expect(!browser.isSelecting && browser.isShowingResults)
        browser.cancelByEscape()
        #expect(!browser.isShowingResults)
    }

    @Test func statusBarHasNumberOfSelected() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        #expect(browser.countTitle(isTouch: false).key == "%lld items")
        browser.select(fixture.files[0])
        #expect(String(localized: browser.countTitle(isTouch: false)).contains("1"))
        #expect(browser.countTitle(isTouch: false).key == "%lld of %lld selected")
        #expect(browser.countTitle(isTouch: true).key == "%lld items")
        browser.clearSelection()
        browser.startSelecting()
        #expect(browser.countTitle(isTouch: false).key == "%lld of %lld selected")
    }

    // MARK: Widths

    /// What the smallest window, 860 points wide, leaves next to the sidebar.
    private static let narrowest = 860 - Theme.Metrics.sidebarWidth - 1

    private func width(_ items: [ActionBar.Item], _ language: String, hasTexts: Bool) throws -> CGFloat {
        let titles = try items.reduce(into: [:]) { $0[$1] = try StringCatalogTests.text($1.rowTitle, in: language) }
        let row = ActionRow(items: items) { item in
            ActionRowLabel(title: Text(verbatim: titles[item] ?? ""), icon: item.icon(in: .list), hasText: hasTexts)
        }
        return NSHostingController(rootView: row).view.fittingSize.width + 2 * ActionRowLabel.edge
    }

    @Test(arguments: ["en", "cs"]) func textsFitInNarrowestWindow(language: String) throws {
        for items in [Self.folderItems, Self.trashItems] {
            for first in [ActionBar.Item.select, .done] {
                let row = [first] + items.dropFirst()
                let (withTexts, icons) = try (
                    width(row, language, hasTexts: true), width(row, language, hasTexts: false)
                )
                #expect(withTexts <= Self.narrowest, "\(row)")
                #expect(icons < withTexts)
            }
        }
        let names = try Self.folderItems.map { try StringCatalogTests.text($0.rowTitle, in: language) }
        #expect(
            names
                == (language == "cs"
                    ? ["Vybrat", "Přesunout", "V zařízení", "Do koše", "Další", "Řadit"]
                    : ["Select", "Move", "On Device", "Trash", "More", "Sort"]))
    }

    /// The divider tells how wide the first button is.
    @Test func textsGiveWayToIconsAllAtOnce() async throws {
        let browser = try await makeFixture().browser
        let line = try await dividerPlace(browser, width: Self.narrowest)
        let withoutTexts = try await dividerPlace(browser, width: 330)
        #expect(line > withoutTexts + 20)
        // The same in a row that is only a little too narrow.
        let needed = try width(Self.folderItems, "en", hasTexts: true)
        #expect(try await dividerPlace(browser, width: needed + 2) == line)
        #expect(try await dividerPlace(browser, width: needed - 2) == withoutTexts)
    }

    private func dividerPlace(_ browser: VaultBrowser, width: CGFloat) async throws -> Int {
        let size = CGSize(width: width.rounded(), height: 40)
        func pixels(_ view: some View) throws -> Pixels {
            let host = NSHostingView(
                rootView: view.frame(width: size.width, height: size.height).background(Theme.Colors.background))
            host.frame = CGRect(origin: .zero, size: size)
            return try Pixels(pointsOf: host)
        }
        let line = try pixels(Theme.Colors.controlBorder)[0, 0]
        let row = try pixels(ActionRowView(model: browser, onPrompt: { _ in }))
        // A column of the divider has its color in the whole height of the divider.
        let place = (0..<row.width).first { column in
            (14..<26).allSatisfy { row[column, $0].distance(to: line) < 0.02 }
        }
        return try #require(place)
    }

    /// Otherwise the list would move.
    @Test func heightNeverChanges() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        let height = height(of: browser)
        #expect(height >= 36 && height < 50)
        await select([fixture.files[0]], in: browser)
        #expect(self.height(of: browser) == height)
        browser.startSelecting()
        #expect(self.height(of: browser) == height)
        await browser.go(to: .trash)
        #expect(self.height(of: browser) == height)
    }

    private func height(of browser: VaultBrowser) -> CGFloat {
        NSHostingController(rootView: ActionRowView(model: browser, onPrompt: { _ in }))
            .sizeThatFits(in: CGSize(width: Self.narrowest, height: 1000)).height
    }

    @Test func iconsExist() {
        for item in Self.folderItems + Self.trashItems + [.done] {
            #expect(NSImage(systemSymbolName: item.icon(in: .list), accessibilityDescription: nil) != nil)
        }
    }
}
#endif
