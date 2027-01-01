#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Synchronization
import Testing

@testable import SealedSealUI

/// Which columns the list on the Mac has, how wide they are and what they show.
@MainActor @Suite struct ListColumnsTests {
    nonisolated private static let languages = ["en", "cs"]

    private static func texts(_ language: String) -> ListTextWidths { .of(Locale(identifier: language)) }

    /// A row of the list in a window of this width.
    private static func row(inWindow width: CGFloat) -> CGFloat { width - Theme.Metrics.sidebarWidth - 1 - 32 }

    private static func columns(_ widths: [CGFloat], _ language: String) -> ListColumns {
        var columns = ListColumns()
        for width in widths { columns.adapt(to: row(inWindow: width), texts: texts(language)) }
        return columns
    }

    private func makeBrowser() async throws -> (InMemoryVaultService, VaultBrowser) {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made up")
        await service.setSynchronized(true)
        return (service, VaultBrowser(service: service, defaults: MemoryDefaults(), onLocked: {}))
    }

    // MARK: Which columns

    @Test(arguments: languages) func widerWindowHasMoreColumns(language: String) {
        let shown = [860, 900, 1000, 1100, 1280, 2000].map { width in
            let columns = Self.columns([width], language)
            return [columns.hasType, columns.hasDate]
        }
        #expect(
            shown == [[false, false], [false, false], [true, false], [true, true], [true, true], [true, true]])
    }

    /// A column hides at one width and returns only at a larger one.
    @Test(arguments: languages) func columnsDoNotJumpAroundLimit(language: String) throws {
        func changes(_ widths: [CGFloat]) -> [CGFloat] {
            var (columns, changes) = (ListColumns(), [CGFloat]())
            for width in widths {
                let old = columns
                columns.adapt(to: Self.row(inWindow: width), texts: Self.texts(language))
                if columns != old { changes.append(width) }
            }
            return changes
        }
        let widths = (860...1280).map { CGFloat($0) }
        let wider = changes(widths)
        let narrower = changes([1280] + widths.reversed()).dropFirst()
        try #require(wider.count == 2 && narrower.count == 2)
        for (shows, hides) in zip(wider, narrower.reversed()) {
            #expect(shows - hides >= ListColumns.reserve)
            // The list takes the columns of the start and then those of the limit, and moving around it changes nothing more.
            for limit in [shows, hides] {
                let around = (0..<5).flatMap { _ in [limit - 3, limit + 3] }
                #expect(changes([860] + around).count <= 2 && changes([1280] + around).count <= 2)
            }
        }
    }

    // MARK: Widths

    /// Whole in the space the column has: the ordinary ones on one line, those about another device on two.
    @Test(arguments: languages) func everyStatusFits(language: String) throws {
        let space = Self.texts(language).status
        #expect(space < 190)
        func size(_ status: StatusText, width: CGFloat) -> CGSize {
            let label = StatusLabel(status: status, isOnTwoLines: true).font(Theme.Fonts.body)
                .environment(\.locale, Locale(identifier: language))
            return NSHostingController(rootView: label).sizeThatFits(in: CGSize(width: width, height: 1000))
        }
        let line = NSHostingController(rootView: Text(verbatim: "A").font(Theme.Fonts.body)).view.fittingSize.height
        for status in ListTextWidths.statuses {
            let (whole, shown) = (size(status, width: 10_000), size(status, width: space))
            let text = status.words(in: Locale(identifier: language))
            #expect(shown.width <= space, "\(text)")
            #expect(whole.height < 1.5 * line)
            if status.isLong {
                #expect(shown.height > 1.5 * line && shown.height < 2.5 * line, "\(text)")
            } else {
                #expect(whole.width <= space && shown.height == whole.height, "\(text)")
            }
        }
        // The table of the states has no text that is missing here.
        let known = Set(ListTextWidths.statuses.map(\.text.key))
        #expect(
            StatusLabelTests.table.allSatisfy { known.contains(StatusText($0.status, isSynchronized: true).text.key) })
    }

    @Test(arguments: ["en_US", "cs_CZ", "en_CZ", "de_DE", "ja_JP"]) func everyDateFits(language: String) {
        let locale = Locale(identifier: language)
        let space = ListTextWidths.of(locale).date
        #expect(space < 120)
        for day in 0..<366 {
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(day) * 86_400)
            let text = Text(verbatim: CatalogEntry.shortDate(date, in: locale)).font(Theme.Fonts.body)
            #expect(NSHostingController(rootView: text).view.fittingSize.width <= space)
        }
    }

    /// As drawn in the smallest window: a name of almost 220 points looks the same as in a wide one, so it is not cut.
    @Test(arguments: languages, [false, true]) func nameHasItsSpaceInNarrowestWindow(
        language: String, isSelecting: Bool
    ) async throws {
        let (service, browser) = try await makeBrowser()
        var name = "najem"
        func width(_ name: String) -> CGFloat {
            NSHostingController(rootView: Text(verbatim: name).font(Theme.Fonts.body)).view.fittingSize.width
        }
        while width(name + "l.pdf") <= ListColumns.nameWidth { name += "l" }
        name += ".pdf"
        #expect(width(name) > ListColumns.nameWidth - 5)
        for name in [name, String(repeating: "l", count: 200)] {
            try await service.addFile(named: name, content: Data("made up".utf8))
        }
        await browser.reload()
        for item in browser.items { await browser.loadStatus(of: item.id) }
        if isSelecting { browser.startSelecting() }
        func draw(_ item: CatalogEntry, inWindow width: CGFloat) throws -> Pixels {
            let size = CGSize(width: Self.row(inWindow: width), height: ListMetrics.columnsHeight)
            return try Self.draw(
                ItemRow(model: browser, entry: item, isSelected: false, columns: Self.columns([width], language)),
                size, language)
        }
        let item = try #require(browser.items.first { $0.name == name })
        let other = try #require(browser.items.first { $0.name != name })
        let start = ListColumns.padding + 28 + ListColumns.pictureSpacing + (isSelecting ? ListColumns.markWidth : 0)
        let space = Int(start)..<Int(start + ListColumns.nameWidth)
        func differences(_ one: Pixels, _ two: Pixels) -> Int {
            space.reduce(0) { count, column in
                count + (0..<one.height).filter { one[column, $0].distance(to: two[column, $0]) > 0.1 }.count
            }
        }
        #expect(try differences(draw(item, inWindow: 860), draw(item, inWindow: 1600)) == 0)
        // The same check finds a name that is cut.
        #expect(try differences(draw(other, inWindow: 860), draw(other, inWindow: 1600)) > 0)
    }

    // MARK: Dates

    @Test func dateIsThatOfOrder() {
        let (added, original) = (Date(timeIntervalSince1970: 2_000_000), Date(timeIntervalSince1970: 1_000_000))
        func item(_ kind: EntryKind, _ original: Date?) -> CatalogEntry {
            CatalogEntry(
                id: FileID(), parentID: nil, name: "a", kind: kind, layout: nil, createdAt: added, modifiedAt: .now,
                originalDate: original)
        }
        #expect(item(.photo, original).shownDate == original)
        #expect(item(.photo, nil).shownDate == added)
        #expect(item(.folder, nil).shownDate == added)
    }

    @Test func dateIsShortAndHelpIsFull() throws {
        let date = try #require(
            Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 14, minute: 5)))
        #expect(CatalogEntry.shortDate(date, in: Locale(identifier: "en_US")) == "Mar 9, 2026")
        #expect(CatalogEntry.shortDate(date, in: Locale(identifier: "cs_CZ")).filter { $0.isNumber } == "932026")
        let full = CatalogEntry.fullDate(date, in: Locale(identifier: "cs_CZ"))
        #expect(full.contains("března 2026") && full.contains("14:05"))
    }

    // MARK: Order

    /// The actions of the headings; a window that is not shown passes no clicks on.
    @Test func headingsSortAndOrderOutlivesItsColumn() async throws {
        let (service, browser) = try await makeBrowser()
        for name in ["b.txt", "a.pdf", "c.jpg"] { try await service.addFile(named: name, content: Data([1])) }
        await browser.reload()
        let host = NSHostingView(rootView: MainWindowView(model: browser, layout: .constant(.list)))
        func resize(to width: CGFloat) {
            host.frame = CGRect(x: 0, y: 0, width: width, height: 720)
            host.layoutSubtreeIfNeeded()
        }
        for criterion in [ItemOrder.Criterion.type, .date] {
            resize(to: 1280)
            let heading = SortHeading(model: browser, criterion: criterion)
            heading.sort()
            #expect(browser.order == ItemOrder(criterion: criterion, isAscending: criterion == .type))
            heading.sort()
            #expect(browser.order == ItemOrder(criterion: criterion, isAscending: criterion != .type))
            let (order, items) = (browser.order, browser.items.map(\.id))
            resize(to: 860)
            #expect(!Self.columns([1280, 860], "en").hasType)
            #expect(browser.order == order && browser.items.map(\.id) == items)
        }
    }

    // MARK: Trash

    @Test func trashHasDateOfDeletion() async throws {
        let days = (1...4).map { Date(timeIntervalSince1970: Double($0) * 86_400) }
        let now = Mutex(days[0])
        let service = InMemoryVaultService(now: { now.withLock { $0 } })
        _ = try await service.createVault(password: "made up")
        let browser = VaultBrowser(service: service, defaults: MemoryDefaults(), onLocked: {})
        let folder = try await service.createFolder(named: "Folder", in: nil)
        let inside = try await service.addFile(named: "inside.txt", content: Data([1]), into: folder.id)
        let file = try await service.addFile(named: "file.txt", content: Data([1]))
        let kept = try await service.addFile(named: "kept.txt", content: Data([1]))
        func dates() -> [FileID: Date?] {
            Dictionary(uniqueKeysWithValues: browser.items.map { ($0.id, browser.listDate(of: $0)) })
        }
        await browser.reload()
        #expect(dates() == [folder.id: days[0], file.id: days[0], kept.id: days[0]])

        now.withLock { $0 = days[1] }
        await browser.moveToTrash([file.id])
        now.withLock { $0 = days[2] }
        await browser.moveToTrash([folder.id])
        now.withLock { $0 = days[3] }
        #expect(dates() == [kept.id: days[0]])
        await browser.go(to: .trash)
        // What was deleted with its folder is only in it.
        #expect(browser.items.map(\.id) == [folder.id, file.id])
        #expect(dates() == [folder.id: days[2], file.id: days[1]])

        await browser.restore([folder.id])
        await browser.go(to: .folder(folder.id))
        #expect(dates() == [inside.id: days[0]])
    }

    /// As drawn: only the column of the date depends on the deletion, and only in the trash. Without a date it is empty
    /// and the others keep their places.
    @Test(arguments: languages) func onlyDateOfTrashDependsOnDeletion(language: String) async throws {
        let (_, browser) = try await makeBrowser()
        await browser.reload()
        func item(_ deletion: Date?) -> CatalogEntry {
            CatalogEntry(
                id: id, parentID: nil, name: "a.pdf", kind: .pdf, layout: nil,
                createdAt: Date(timeIntervalSince1970: 1_000_000_000), modifiedAt: .now, trashedAt: deletion)
        }
        let id = FileID()
        let (deleted, unknown) = (item(Date(timeIntervalSince1970: 1_700_000_000)), item(nil))
        let columns = Self.columns([1280], language)
        try #require(columns.hasDate)
        let size = CGSize(width: Self.row(inWindow: 1280), height: ListMetrics.columnsHeight)
        func draw(_ item: CatalogEntry) throws -> Pixels {
            try Self.draw(
                ItemRow(model: browser, entry: item, isSelected: false, columns: columns), size, language)
        }
        func differences(_ one: Pixels, _ two: Pixels) -> [Int] {
            (0..<one.width).filter { column in
                (0..<one.height).contains { one[column, $0].distance(to: two[column, $0]) > 0.1 }
            }
        }
        let texts = Self.texts(language)
        let end = size.width - ListColumns.padding - texts.status - ListColumns.sizeWidth - 2 * ListColumns.spacing
        let space = Int(end - texts.date)...Int(end)

        let inFolder = try draw(deleted)
        #expect(try differences(inFolder, draw(unknown)).isEmpty)
        await browser.go(to: .trash)
        let (inTrash, empty) = (try draw(deleted), try draw(unknown))
        for changed in [differences(inFolder, inTrash), differences(inTrash, empty)] {
            #expect(!changed.isEmpty && changed.allSatisfy(space.contains))
        }
        let background = empty[0, 0]
        #expect(
            space.allSatisfy { column in
                (0..<empty.height).allSatisfy { empty[column, $0].distance(to: background) < 0.01 }
            })
    }

    @Test func headingOfTrashNamesDeletion() throws {
        typealias Criterion = ItemOrder.Criterion
        func titles(_ title: (Criterion) -> LocalizedStringResource, _ language: String) throws -> [String] {
            try Criterion.allCases.map { try StringCatalogTests.text(title($0), in: language) }
        }
        #expect(try titles(\.titleInTrash, "en") == ["Name", "Deleted", "Size", "Type"])
        #expect(try titles(\.titleInTrash, "cs") == ["Název", "Smazáno", "Velikost", "Typ"])
        #expect(try titles(\.title, "en") == ["Name", "Date", "Size", "Type"])
        #expect(try titles(\.title, "cs") == ["Název", "Datum", "Velikost", "Typ"])
        let spoken = LocalizedStringResource.mainWindow("Deleted on \("1. 3. 2026")")
        #expect(try StringCatalogTests.text(spoken, in: "en", argument: "1. 3. 2026") == "Deleted on 1. 3. 2026")
        #expect(try StringCatalogTests.text(spoken, in: "cs", argument: "1. 3. 2026") == "Smazáno 1. 3. 2026")
    }

    @Test(arguments: ["en_US", "cs_CZ", "en_CZ", "de_DE", "ja_JP"]) func headingOfTrashFits(locale: String) throws {
        let language = locale.hasPrefix("cs") ? "cs" : "en"
        let title = try StringCatalogTests.text(ItemOrder.Criterion.date.titleInTrash, in: language)
        let heading = Text(verbatim: title).font(Theme.Fonts.sectionHeading)
            .tracking(Theme.Fonts.sectionHeadingTracking).textCase(.uppercase)
        let width = NSHostingController(rootView: heading).view.fittingSize.width
        #expect(width <= ListTextWidths.of(Locale(identifier: locale)).date)
    }

    /// The order of the folders leaves no mark in the trash.
    @Test func headingOfTrashShowsNoOrder() async throws {
        let (_, browser) = try await makeBrowser()
        let size = CGSize(width: Self.row(inWindow: 1280), height: 34)
        func draw() throws -> [Pixels.RGB] {
            try Self.draw(ListHeading(model: browser, columns: Self.columns([1280], "en")), size, "en").all
        }
        await browser.reload()
        let byName = try draw()
        browser.sort(by: .date)
        #expect(try draw() != byName)
        await browser.go(to: .trash)
        let inTrash = try draw()
        await browser.go(to: .folder(nil))
        browser.sort(by: .name)
        await browser.go(to: .trash)
        #expect(try draw() == inTrash)
    }

    private static func draw(_ view: some View, _ size: CGSize, _ language: String) throws -> Pixels {
        let host = NSHostingView(
            rootView: view.environment(\.isTouch, false).environment(\.locale, Locale(identifier: language))
                .environment(\.colorScheme, .dark).frame(width: size.width, height: size.height)
                .background(Theme.Colors.background))
        host.frame = CGRect(origin: .zero, size: size)
        return try Pixels(pointsOf: host)
    }
}
#endif
