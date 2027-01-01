#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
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
            let view = ItemRow(
                model: browser, entry: item, isSelected: false, columns: Self.columns([width], language))
            let host = NSHostingView(
                rootView: view.environment(\.isTouch, false).environment(\.locale, Locale(identifier: language))
                    .environment(\.colorScheme, .dark).frame(width: size.width, height: size.height)
                    .background(Theme.Colors.background))
            host.frame = CGRect(origin: .zero, size: size)
            return try Pixels(pointsOf: host)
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

    /// It is ordered by another date, and the other columns are as elsewhere.
    @Test func trashHasNoDate() {
        for width in [860, 1000, 1280] as [CGFloat] {
            let columns = Self.columns([width], "en")
            #expect(!columns.withoutDate.hasDate && columns.withoutDate.hasType == columns.hasType)
        }
    }
}
#endif
