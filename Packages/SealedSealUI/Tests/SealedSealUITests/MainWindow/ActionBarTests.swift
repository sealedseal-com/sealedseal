import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The bar with the actions at the bottom of a narrow window.
@MainActor @Suite struct ActionBarTests {
    private struct Fixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        let folder: FileID
        let files: [FileID]
    }

    /// The top level has a folder and two files.
    private func makeFixture(isSynchronized: Bool = true) async throws -> Fixture {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        await service.setSynchronized(isSynchronized)
        let folder = try await service.createFolder(named: "Contracts", in: nil).id
        var files: [FileID] = []
        for name in ["a.txt", "b.txt"] {
            files.append(try await service.addFile(named: name, content: Data("made up".utf8), into: nil).id)
        }
        let browser = VaultBrowser(service: service, onOpenFile: { _ in }, onLocked: {})
        await browser.reload()
        return Fixture(service: service, browser: browser, folder: folder, files: files)
    }

    private func bar(_ browser: VaultBrowser, isHeaderTight: Bool = false) -> ActionBar {
        ActionBar(for: browser, canShareOut: true, hasSettings: true, isHeaderTight: isHeaderTight)
    }

    private func select(_ ids: [FileID], in browser: VaultBrowser) async {
        browser.clearSelection()
        for id in ids { browser.select(id, .toggle) }
        await browser.loadSelectedStatuses()
    }

    // MARK: What it offers

    @Test func folderHasEverythingEnabled() async throws {
        let bar = bar(try await makeFixture().browser)
        #expect(bar.items == [.importItems, .newFolder, .sort, .layout, .more])
        #expect(bar.disabled.isEmpty)
        #expect(bar.more == ActionBar.More(hasTrash: true, hasSettings: true))
    }

    @Test func trashHasOnlyWhatMakesSense() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.moveToTrash(fixture.files)
        await browser.go(to: .trash)
        #expect(bar(browser).items == [.emptyTrash, .layout, .more] && bar(browser).disabled.isEmpty)
        #expect(bar(browser).more == ActionBar.More(hasSettings: true))
        // A tap selects one item also without the mode.
        _ = browser.selectByTap(fixture.files[0])
        #expect(bar(browser).more.itemActions == [.restore, .deletePermanently])
        browser.emptyTrashProgress = EmptyTrashProgress(total: 2)
        #expect(bar(browser).disabled == [.emptyTrash])
        browser.emptyTrashProgress = nil
        await browser.emptyTrash(try #require(await browser.trashToEmpty()))
        #expect(bar(browser).disabled == [.emptyTrash])
    }

    @Test func selectingInFolder() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        browser.startSelecting()
        #expect(bar(browser).items == [.share, .move, .keep, .moveToTrash, .more])
        #expect(bar(browser).disabled == [.share, .move, .keep, .moveToTrash, .more])
        for ids in [[files[0]], files] {
            await select(ids, in: browser)
            #expect(bar(browser).items == [.share, .move, .keep, .moveToTrash, .more])
            // Only one item can be renamed, otherwise nothing is left for More.
            #expect(bar(browser).more.itemActions == (ids.count == 1 ? [.rename] : []))
            #expect(bar(browser).disabled == (ids.count == 1 ? [] : [.more]))
        }
        await select(files + [fixture.folder], in: browser)
        // A folder cannot be shared.
        #expect(bar(browser).disabled == [.share, .more])
        await fixture.service.setState(.waitingForWiFi, of: files[0])
        await browser.reload()
        await select(files, in: browser)
        #expect(bar(browser).more == ActionBar.More(itemActions: [.uploadOverCellular]))
        #expect(bar(browser).disabled.isEmpty)
    }

    @Test func selectingInTrash() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.moveToTrash(fixture.files)
        await browser.go(to: .trash)
        browser.startSelecting()
        #expect(bar(browser).items == [.restore, .deletePermanently])
        #expect(bar(browser).disabled == [.restore, .deletePermanently])
        for ids in [[fixture.files[0]], fixture.files] {
            await select(ids, in: browser)
            #expect(bar(browser).disabled.isEmpty)
        }
    }

    /// Until the vault synchronizes, nothing speaks of what is on the device.
    @Test func withoutSyncThereIsNoChoiceOfContent() async throws {
        let fixture = try await makeFixture(isSynchronized: false)
        fixture.browser.startSelecting()
        #expect(bar(fixture.browser).items == [.share, .move, .moveToTrash, .more])
    }

    @Test func barGivesWayToKeyboardOnlyInSearch() async throws {
        let browser = try await makeFixture().browser
        // The keyboard may belong to the sheet with a name.
        #expect(browser.showsActionBar(isKeyboardOpen: true))
        browser.openSearch()
        #expect(!browser.showsActionBar(isKeyboardOpen: true) && browser.showsActionBar(isKeyboardOpen: false))
        browser.search(for: "a")
        await browser.indexing?.value
        #expect(browser.isShowingResults)
        // No folder is open, so there is nowhere to put new items.
        #expect(bar(browser).items == [.importItems, .newFolder, .sort, .layout, .more])
        #expect(bar(browser).disabled == [.importItems, .newFolder])
        browser.endSearch()
        #expect(bar(browser).disabled.isEmpty && browser.showsActionBar(isKeyboardOpen: true))
    }

    // MARK: Nothing is lost

    /// The menu of the header had these actions before the bar.
    @Test func everyActionOfOldMenuIsReachable() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        await fixture.service.setState(.waitingForWiFi, of: files[0])
        await browser.reload()
        // With very large text also the search, which otherwise has a button in the header.
        #expect(bar(browser, isHeaderTight: true).more.hasSearch && !bar(browser).more.hasSearch)
        await select([files[0]], in: browser)
        #expect(
            bar(browser).more.itemActions
                == [.open, .rename, .share, .move, .uploadOverCellular, .chooseMode, .moveToTrash])
        #expect(bar(browser).more.hasTrash && bar(browser).more.hasSettings)
        await select(files, in: browser)
        #expect(bar(browser).more.itemActions == [.share, .move, .uploadOverCellular, .chooseMode, .moveToTrash])

        browser.search(for: "a")
        await browser.indexing?.value
        await select([files[0]], in: browser)
        #expect(bar(browser).more.itemActions.isSuperset(of: [.open, .showInFolder, .rename]))
        browser.endSearch()

        // While selecting, each is either in the bar or in More, never in both.
        browser.startSelecting()
        await select(files, in: browser)
        let all = browser.itemActions(for: browser.selectedItems, canShareOut: true, isInTrash: false, isTouch: true)
        #expect(all == [.share, .move, .uploadOverCellular, .chooseMode, .moveToTrash])
        #expect(bar(browser).more.itemActions == all.subtracting([.share, .move, .chooseMode, .moveToTrash]))
    }

    /// The Mac uses the same list for its menus.
    @Test func menuOnMacStays() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await select([fixture.files[0]], in: browser)
        let file = browser.itemActions(for: browser.selectedItems, canShareOut: false, isInTrash: false, isTouch: false)
        #expect(file == [.open, .rename, .export, .move, .chooseMode, .moveToTrash])
        await select([fixture.folder], in: browser)
        let folder = browser.itemActions(
            for: browser.selectedItems, canShareOut: false, isInTrash: false, isTouch: false)
        #expect(folder == file.subtracting([.export]).union([.choosePicture]))
    }

    /// The sidebar stays next to the open trash, and its folders are not in it.
    @Test func menuOfFolderInSidebarStaysWithOpenTrash() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        let folder = try #require(browser.folders.first).entry
        await browser.go(to: .trash)
        let actions = browser.itemActions(for: [folder], canShareOut: false, isInTrash: false, isTouch: false)
        #expect(actions.isSuperset(of: [.rename, .move, .moveToTrash]))
        #expect(actions.isDisjoint(with: [.restore, .deletePermanently]))
    }

    #if os(macOS)
    // MARK: Widths

    private static let bars: [[ActionBar.Item]] = [
        [.importItems, .newFolder, .sort, .layout, .more], [.share, .move, .keep, .moveToTrash, .more],
        [.restore, .deletePermanently], [.emptyTrash, .layout, .more],
    ]

    private func size(of view: some View) -> CGSize { NSHostingController(rootView: view).view.fittingSize }

    /// The width the bar needs, with the font in the size iPhone uses.
    private func width(
        _ items: [ActionBar.Item], _ language: String, fontSize: CGFloat, _ place: ActionBarLabel.TextPlace
    ) throws -> CGFloat {
        let titles = try items.flatMap { item in
            try [MainWindowView.ItemLayout.list, .grid].map { layout in
                (item, layout, try StringCatalogTests.text(item.title(in: layout), in: language))
            }
        }
        // The longer of the two names of the switch.
        let longest = Dictionary(grouping: titles, by: \.0).compactMapValues { $0.max { $0.2.count < $1.2.count } }
        let row = ActionBarRow {
            ForEach(items, id: \.self) { item in
                if let (_, layout, title) = longest[item] {
                    ActionBarLabel(
                        title: Text(verbatim: title), icon: item.icon(in: layout), textPlace: place,
                        font: .system(size: fontSize))
                }
            }
        }
        return size(of: row).width + 2 * ActionBarRow.edge
    }

    /// 11 points is the usual size, 15 is two steps larger.
    @Test(arguments: ["en", "cs"]) func textsFitOnNarrowestIPhone(language: String) throws {
        for items in Self.bars {
            for fontSize in [11, 13, 15] as [CGFloat] {
                let width = try width(items, language, fontSize: fontSize, .underIcon)
                #expect(width <= 375, "\(items) \(fontSize)")
            }
            // In landscape.
            #expect(try width(items, language, fontSize: 11, .besideIcon) <= 667)
            // Without texts always, also in the narrowest window of iPad.
            #expect(try width(items, language, fontSize: 11, .hidden) <= 320)
        }
    }

    @Test func itemsAreLargeEnoughAndFillTheBar() throws {
        for place in [ActionBarLabel.TextPlace.underIcon, .besideIcon, .hidden] {
            let label = size(of: ActionBarLabel(title: Text(verbatim: "A"), icon: "plus", textPlace: place))
            #expect(label.width >= 44 && label.height >= 44)
        }
        for item in Self.bars.joined() {
            for layout in [MainWindowView.ItemLayout.list, .grid] {
                #expect(NSImage(systemSymbolName: item.icon(in: layout), accessibilityDescription: nil) != nil)
            }
        }
    }

    /// The real bar drops the texts when they do not fit and with very large text, and never gets wider.
    @Test func textsGiveWayToIcons() async throws {
        let browser = try await makeFixture().browser
        func picture(width: CGFloat, _ typeSize: DynamicTypeSize) throws -> [Pixels.RGB] {
            let bar = ActionBarView(
                model: browser, layout: .constant(.list), onPrompt: { _ in }, onSettings: {}, onImport: { _ in }
            )
            .environment(\.isTouch, true).environment(\.dynamicTypeSize, typeSize)
            let size = NSHostingController(rootView: bar).sizeThatFits(in: CGSize(width: width, height: 1000))
            #expect(size.width <= width && size.height >= 44 && size.height < 60)
            let host = NSHostingView(rootView: bar.frame(width: width, height: 60).background(Theme.Colors.background))
            host.frame = CGRect(x: 0, y: 0, width: width, height: 60)
            return try Pixels(pointsOf: host).all
        }
        // The Mac draws the icons in one size, so without the texts the pictures are equal.
        #expect(try picture(width: 375, .large) != picture(width: 375, .accessibility5))
        #expect(try picture(width: 229, .large) == picture(width: 229, .accessibility5))
    }
    #endif
}
