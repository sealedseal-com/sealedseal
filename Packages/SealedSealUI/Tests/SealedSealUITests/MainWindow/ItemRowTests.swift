#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The rows of the list. On iPhone and iPad the picture is centered against the name and the details together.
@MainActor @Suite struct ItemRowTests {
    /// Where something is drawn, in points from the top left corner.
    private struct Ink {
        var columns: ClosedRange<Int>
        var rows: ClosedRange<Int>
        var middle: Double { Double(rows.lowerBound + rows.upperBound + 1) / 2 }
    }

    private static let width: CGFloat = 300
    /// Where the content of a row starts.
    private static let left = Int(ListMetrics.selectionReach)
    private static let side = Int(ItemPicture.rowSide(isTouch: true))
    private static let longName = String(repeating: "Handover protocol of the flat ", count: 4) + ".jpg"

    private func makeBrowser() async throws -> (InMemoryVaultService, VaultBrowser) {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made up")
        await service.setSynchronized(true)
        return (service, VaultBrowser(service: service, onLocked: {}))
    }

    /// Everything the row shows is loaded before, so that nothing has to be waited for.
    private func load(_ browser: VaultBrowser) async {
        await browser.reload()
        for item in browser.items {
            await browser.loadStatus(of: item.id)
            _ = await browser.thumbnail(of: item, .row)
        }
    }

    private func row(
        _ browser: VaultBrowser, _ entry: CatalogEntry, typeSize: DynamicTypeSize = .large, isTouch: Bool = true
    ) -> some View {
        ItemRow(model: browser, entry: entry, isSelected: browser.selection.contains(entry.id))
            .environment(\.isTouch, isTouch).environment(\.isNarrow, isTouch)
            .environment(\.dynamicTypeSize, typeSize).environment(\.locale, Locale(identifier: "en"))
            .environment(\.colorScheme, .dark)
    }

    private func height(_ view: some View, width: CGFloat = Self.width) -> CGFloat {
        NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
    }

    /// Draws the view on black, one pixel for a point.
    private func pixels(_ view: some View, width: CGFloat = Self.width, space: CGFloat? = nil) throws -> Pixels {
        let size = CGSize(width: space ?? width, height: height(view, width: width))
        let host = NSHostingView(
            rootView: view.frame(width: width).frame(width: size.width, alignment: .leading).background(.black))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height.rounded(.up)),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try Pixels(try #require(bitmap.cgImage))
    }

    private func ink(_ pixels: Pixels, columns: Range<Int>, rows: Range<Int>? = nil) throws -> Ink {
        var found: Ink?
        for row in rows ?? 0..<pixels.height {
            for column in columns where pixels[column, row].luminance > 0.12 {
                let old = found ?? Ink(columns: column...column, rows: row...row)
                found = Ink(
                    columns: min(old.columns.lowerBound, column)...max(old.columns.upperBound, column),
                    rows: old.rows.lowerBound...row)
            }
        }
        return try #require(found)
    }

    /// Letters do not fill their lines evenly, hence the tolerance.
    private func expectCentered(
        _ pixels: Pixels, pictureAt left: Int = Self.left, _ name: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let picture = try ink(pixels, columns: left..<left + Self.side)
        let text = try ink(pixels, columns: left + Self.side + 4..<pixels.width)
        #expect(abs(picture.middle - text.middle) <= 3, "\(name)", sourceLocation: sourceLocation)
        #expect(
            abs(picture.middle - Double(pixels.height) / 2) <= 2, "\(name)", sourceLocation: sourceLocation)
    }

    @Test func pictureIsCenteredAgainstBothLines() async throws {
        let (service, browser) = try await makeBrowser()
        _ = try await service.createFolder(named: "Folder", in: nil)
        for name in ["photo.jpg", "video.mov", Self.longName, "backup.zip"] {
            let id = try await service.addFile(named: name, content: Data(count: 1000), into: nil).id
            if !name.hasSuffix("zip") { await service.setThumbnail(try ThumbnailTests.thumbnail(), of: id) }
            await service.setState(name.hasSuffix("mov") ? .uploading(percent: 43) : .onDevice, of: id)
        }
        await load(browser)
        #expect(browser.items.count == 5)
        for typeSize in [DynamicTypeSize.large, .accessibility5] {
            for item in browser.items {
                try expectCentered(pixels(row(browser, item, typeSize: typeSize)), "\(item.name), \(typeSize)")
            }
        }

        browser.startSelecting()
        let photo = try #require(browser.items.first { $0.name == "photo.jpg" })
        browser.select(photo.id, .toggle)
        for typeSize in [DynamicTypeSize.large, .accessibility5] {
            // Without its empty margin.
            let mark = Int(NSHostingController(rootView: SelectionMark(isSelected: true)).view.fittingSize.width) - 2
            for item in browser.items {
                let drawn = try pixels(row(browser, item, typeSize: typeSize))
                try expectCentered(drawn, pictureAt: Self.left + mark + 12, "selecting \(item.name), \(typeSize)")
                let middle = try ink(drawn, columns: Self.left..<Self.left + mark).middle
                #expect(abs(middle - Double(drawn.height) / 2) <= 2, "\(item.name), \(typeSize)")
            }
        }
        browser.endSelecting()

        for item in browser.items { try await service.moveToTrash(item.id) }
        await browser.go(to: .trash)
        await load(browser)
        #expect(browser.items.count == 5)
        for item in browser.items { try expectCentered(pixels(row(browser, item)), "trash \(item.name)") }
    }

    @Test func rowIsOnlyAsHighAsItsContent() async throws {
        let (service, browser) = try await makeBrowser()
        for name in ["photo.jpg", Self.longName] {
            let id = try await service.addFile(named: name, content: Data(count: 1000), into: nil).id
            await service.setState(.onDevice, of: id)
        }
        await load(browser)
        let status = StatusLabel(status: StatusText(ItemStatus(state: .onDevice), isSynchronized: true))
        let details = height(status.font(Theme.Fonts.caption))
        let line = height(Text(verbatim: "photo.jpg").font(Theme.Fonts.body))
        for item in browser.items {
            let name = item.name == Self.longName ? 2 * line : line
            let found = height(row(browser, item))
            let content = max(CGFloat(Self.side), name + ListMetrics.lineSpacing + details)
            #expect(abs(found - (2 * ListMetrics.touchPadding + content)) <= 1, "\(item.name)")
            #expect(found >= 44)
            // The padding was 10 and the distance of the lines 4.
            #expect(found < 20 + max(CGFloat(Self.side), name + 4 + details), "\(item.name)")
        }
    }

    @Test func linesAreOnePointApart() {
        let line = CGSize(width: 40, height: 30)
        let view = ItemLines {
        } picture: {
            Color.white.frame(width: 36, height: 36)
        } name: {
            Color.white.frame(width: line.width, height: line.height)
        } details: {
            Color.white.frame(width: line.width, height: line.height)
        }
        #expect(height(view) == 2 * line.height + ListMetrics.lineSpacing + 2 * ListMetrics.touchPadding)
        #expect((1...2).contains(ListMetrics.lineSpacing))
    }

    @Test func rowOfMacHoldsStatusOnTwoLines() async throws {
        let (service, browser) = try await makeBrowser()
        for name in ["photo.jpg", Self.longName] {
            _ = try await service.addFile(named: name, content: Data(count: 1000), into: nil)
        }
        await load(browser)
        for item in browser.items {
            #expect(height(row(browser, item, isTouch: false), width: 900) == ListMetrics.columnsHeight, "\(item.name)")
        }

        func label(_ status: ItemStatus) -> some View {
            StatusLabel(status: StatusText(status, isSynchronized: true), isOnTwoLines: true)
                .font(Theme.Fonts.body).environment(\.locale, Locale(identifier: "cs"))
        }
        let states: [ItemState] = [
            .missing, .uploading(percent: 100), .waitingForUpload, .notUploadedYet, .uploadingElsewhere(percent: 100),
            .downloading(percent: 100),
            .onDevice, .partial(percent: 100), .inCloudOnly,
        ]
        let line = height(Text(verbatim: "photo.jpg").font(Theme.Fonts.body))
        let width = ListTextWidths.of(Locale(identifier: "cs")).status
        var longest: CGFloat = 0
        for state in states {
            for mode in [StorageMode.alwaysOffline, .alwaysOnline] {
                let status = ItemStatus(state: state, mode: mode, source: .own)
                longest = max(longest, height(label(status).lineLimit(2), width: width))
            }
        }
        #expect(longest >= 2 * line, "no status needs two lines")
        #expect(longest <= ListMetrics.columnsHeight)
        #expect(ListMetrics.columnsHeight < 45)
    }

    /// Neither between the rows nor under the headings of the columns and the last row.
    @Test func listHasNoLines() async throws {
        let (service, browser) = try await makeBrowser()
        for name in ["photo.jpg", "video.mov", "backup.zip"] {
            _ = try await service.addFile(named: name, content: Data(count: 1000), into: nil)
        }
        await load(browser)
        for isTouch in [false, true] {
            let size = CGSize(width: 900, height: 260)
            let host = NSHostingView(
                rootView: ItemsView(model: browser, layout: .list) { _ in }
                    .environment(\.isTouch, isTouch).environment(\.isNarrow, isTouch)
                    .environment(\.locale, Locale(identifier: "en")).environment(\.colorScheme, .dark)
                    .frame(width: size.width, height: size.height).background(.black))
            host.frame = CGRect(origin: .zero, size: size)
            let drawn = try Pixels(of: host)
            let scale = drawn.width / Int(size.width)
            // At the right edge there is nothing but a line; the columns and the texts end before it.
            let edge = (drawn.width - 26 * scale)..<(drawn.width - 20 * scale)
            for row in 0..<drawn.height {
                let isEmpty = edge.allSatisfy { drawn[$0, row].luminance < 0.005 }
                #expect(isEmpty, "touch: \(isTouch), row \(row)")
            }
            // The rows themselves were drawn.
            #expect(drawn.all.contains { $0.luminance > 0.5 })
        }
    }

    /// In a narrow window the way back, the title, the pictures or the marks, and the status bar start at one edge.
    @Test func everythingStartsAtOneEdge() async throws {
        let service = InMemoryVaultService(password: "made up")
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { return #expect(Bool(false)) }
        unlock.password = "made up"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { return #expect(Bool(false)) }
        let folder = try await service.createFolder(named: "Bills", in: nil).id
        _ = try await service.createFolder(named: "Folder", in: folder)
        _ = try await service.addFile(named: "note.txt", content: Data(count: 1000), into: folder)
        let photo = try await service.addFile(named: "photo.jpg", content: Data(count: 1000), into: folder).id
        await service.setThumbnail(try ThumbnailTests.thumbnail(), of: photo)
        var state = SyncState()
        state.phase = .fetching
        service.setSyncState(state)
        await model.sync.refresh()
        // The state arrives through a stream.
        let end = ContinuousClock.now + .seconds(20)
        while model.sync.status == nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.sync.status != nil)
        await browser.go(to: .folder(folder))
        await load(browser)
        #expect(browser.items.count == 3)

        // The items of the bar at the bottom share its width instead.
        let bar = ActionBarView(
            model: browser, layout: .constant(.list), onPrompt: { _ in }, onSettings: nil, onImport: { _ in })
        let barHeight = NSHostingController(rootView: bar.environment(\.isTouch, true))
            .sizeThatFits(in: CGSize(width: 390, height: 600)).height
        let edge = Int(Theme.Metrics.narrowEdge)
        for isSelecting in [false, true] {
            if isSelecting {
                browser.startSelecting()
                browser.select(photo, .toggle)
            }
            let view = MainWindowView(model: browser, layout: .constant(.list))
                .environment(AutoLock {}).environment(model.sync).environment(\.isTouch, true)
                .environment(\.isNarrow, true).environment(\.locale, Locale(identifier: "en"))
                .environment(\.colorScheme, .dark)
            try await OffscreenRenderer.render(
                view, named: "edges-\(isSelecting)", size: CGSize(width: 390, height: 600), languages: ["en"])
            let host = NSHostingView(rootView: view.frame(width: 390, height: 600))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
            let drawn = try Pixels(pointsOf: host)

            // Where each thing that is under the others starts.
            var starts: [Int] = []
            var isInside = false
            for row in 0..<drawn.height - Int(barHeight) {
                guard let start = (0..<edge + 20).first(where: { drawn[$0, row].luminance > 0.12 }) else {
                    isInside = false
                    continue
                }
                if isInside {
                    starts[starts.count - 1] = min(starts[starts.count - 1], start)
                } else {
                    starts.append(start)
                }
                isInside = true
            }
            // The way back or Done, the title, three rows, the number of items, the sync and the lock.
            #expect(starts.count == 8, "\(starts)")
            #expect(starts.allSatisfy { (edge - 1...edge + 1).contains($0) }, "selecting: \(isSelecting), \(starts)")

            guard isSelecting else { continue }
            // The background of the selected row reaches beyond its content on both sides, but not to the window.
            let reach = Int(ListMetrics.selectionReach)
            let selected = (0..<drawn.height).filter {
                drawn[edge - reach / 2, $0].distance(to: drawn[1, $0]) > 0.02
                    && drawn[drawn.width - edge + reach / 2, $0].distance(to: drawn[1, $0]) > 0.02
            }
            #expect(selected.count >= 40, "\(selected.count)")
        }
    }

    /// Folders and files have different proportions: the longer side of each one is that of a thumbnail.
    @Test func iconIsAsLargeAsThumbnail() async throws {
        let (service, browser) = try await makeBrowser()
        _ = try await service.createFolder(named: "Folder", in: nil)
        let names = ["a.jpg", "b.mov", "c.pdf", "d.txt", "e.zip", "f.m4a", "g.docx", "h"]
        for name in names { _ = try await service.addFile(named: name, content: Data(count: 1000), into: nil) }
        let pictured = try await service.addFile(named: "pictured.jpg", content: Data(count: 1000), into: nil).id
        await service.setThumbnail(try ThumbnailTests.thumbnail(), of: pictured)
        await load(browser)
        #expect(browser.items.count == names.count + 2)
        for isTouch in [true, false] {
            let side = Int(ItemPicture.rowSide(isTouch: isTouch))
            for item in browser.items {
                let margin = 6
                let view = ItemPicture(model: browser, entry: item, size: .row).environment(\.isTouch, isTouch)
                    .padding(CGFloat(margin))
                let whole = CGFloat(side + 2 * margin)
                #expect(height(view) == whole, "\(item.name)")
                let found = try ink(pixels(view, width: whole), columns: 0..<Int(whole))
                #expect(abs(max(found.columns.count, found.rows.count) - side) <= 1, "\(item.name), \(found)")
                // Nothing is outside the square. What is lower is in its middle, and what is narrower too on the Mac;
                // on iPhone and iPad it starts at the edge.
                for range in [found.columns, found.rows] {
                    #expect(range.lowerBound >= margin && range.upperBound < margin + side, "\(item.name), \(found)")
                }
                func middle(_ range: ClosedRange<Int>) -> Double { Double(range.lowerBound + range.upperBound + 1) / 2 }
                #expect(abs(middle(found.rows) - Double(whole) / 2) <= 1.5, "\(item.name), \(found)")
                if isTouch {
                    #expect(found.columns.lowerBound <= margin + 2, "\(item.name), \(found)")
                } else {
                    #expect(abs(middle(found.columns) - Double(whole) / 2) <= 1.5, "\(item.name), \(found)")
                }
            }
        }
    }

    /// The name starts at the same place for every icon and does not move when the thumbnail is loaded.
    @Test func picturesDoNotMoveNames() async throws {
        let (service, browser) = try await makeBrowser()
        for name in ["H.pdf", "H.zip", "H.jpg"] {
            _ = try await service.addFile(named: name, content: Data(count: 1000), into: nil)
        }
        await load(browser)
        for isTouch in [true, false] {
            let after = Int(ItemPicture.rowSide(isTouch: isTouch)) + (isTouch ? Self.left : 12)
            let starts = try browser.items.map {
                let drawn = try pixels(row(browser, $0, isTouch: isTouch), width: 900)
                return try ink(drawn, columns: after + 4..<200).columns.lowerBound
            }
            #expect(Set(starts).count == 1, "\(starts)")
        }
    }

    /// For looking at the rows; see `OffscreenRenderer`.
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func renderings() async throws {
        let (service, browser) = try await makeBrowser()
        _ = try await service.createFolder(named: "Smlouvy", in: nil)
        let states: [(String, ItemState)] = [
            ("foto.heic", .onDevice), ("video.mov", .uploading(percent: 43)), ("najem.pdf", .waitingForUpload),
            ("smlouva.pdf", .notUploadedYet), ("zaloha.zip", .missing), ("chata.mov", .uploadingElsewhere(percent: 13)),
            ("nahravka.m4a", .inCloudOnly),
            ("poznamky.txt", .partial(percent: 12)), (Self.longName, .downloading(percent: 58)),
        ]
        for (number, (name, state)) in states.enumerated() {
            let id = try await service.addFile(named: name, content: Data(count: 1_200_000), into: nil).id
            if number < 3 { await service.setThumbnail(try ThumbnailTests.thumbnail(shift: number), of: id) }
            await service.setState(state, of: id)
            // The longest text.
            if state == .notUploadedYet { try await service.setMode(.alwaysOffline, of: id) }
        }
        await load(browser)
        for isSelecting in [false, true] {
            if isSelecting { browser.startSelecting() }
            for item in browser.items[2...4] { browser.select(item.id, .toggle) }
            for (name, isTouch, width) in [("phone", true, 390.0), ("mac", false, 900)]
            where isTouch || !isSelecting {
                try await OffscreenRenderer.render(
                    ItemsView(model: browser, layout: .list) { _ in }
                        .environment(\.isTouch, isTouch).environment(\.isNarrow, isTouch)
                        .background(Theme.Colors.background),
                    named: "rows-\(name)-\(isSelecting)", size: CGSize(width: width, height: 520))
            }
            browser.clearSelection()
        }
    }

    @Test func bothLinesStartAtSameEdge() async throws {
        let (service, browser) = try await makeBrowser()
        // The size of the file starts with the same letter as its name.
        _ = try await service.addFile(named: "1 H.txt", content: Data(count: 1000), into: nil)
        await load(browser)
        let drawn = try pixels(row(browser, try #require(browser.items.first)))
        let text = Self.left + Self.side + 4..<drawn.width
        let whole = try ink(drawn, columns: text)
        let middle = (whole.rows.lowerBound + whole.rows.upperBound) / 2
        let name = try ink(drawn, columns: text, rows: 0..<middle)
        let details = try ink(drawn, columns: text, rows: middle + 1..<drawn.height)
        #expect(abs(name.columns.lowerBound - details.columns.lowerBound) <= 1)
    }

    /// Large text, and the ordinary one, whose place must not depend on the icon or its motion.
    @Test func iconKeepsItsDistanceFromText() throws {
        func label(_ state: ItemState, isMoving: Bool = false, size: CGFloat, type: DynamicTypeSize) -> some View {
            StatusLabel(status: StatusText(ItemStatus(state: state, isMoving: isMoving), isSynchronized: true))
                .font(.system(size: size)).foregroundStyle(.white).environment(\.dynamicTypeSize, type)
                .environment(\.locale, Locale(identifier: "en")).fixedSize()
        }
        for state in [ItemState.uploading(percent: 100), .downloading(percent: 7), .waitingForUpload, .inCloudOnly] {
            let text = StatusText(ItemStatus(state: state), isSynchronized: true)
            let icon = NSHostingController(rootView: Image(systemName: text.icon).font(.system(size: 44)))
                .view.fittingSize.width
            #expect(icon > StatusLabel.iconWidth + 2 * StatusLabel.spacing)
            let view = label(state, size: 44, type: .accessibility5).frame(maxWidth: .infinity, alignment: .leading)
            let drawn = try pixels(view, width: 600)
            // The whole icon is there, and then nothing until the text.
            #expect(try ink(drawn, columns: 0..<Int(icon)).columns.count > Int(icon * 0.8), "\(state)")
            let gap = Int(icon.rounded(.up))..<Int(icon) + Int(StatusLabel.spacing)
            for column in gap {
                for row in 0..<drawn.height { #expect(drawn[column, row].luminance < 0.12, "\(state)") }
            }
        }
        func width(_ isMoving: Bool) -> CGFloat {
            let view = label(.uploading(percent: 43), isMoving: isMoving, size: 12, type: .large)
            return NSHostingController(rootView: view).view.fittingSize.width
        }
        #expect(width(true) == width(false))
    }

    /// The fonts of the Mac do not grow, so the largest text of iPhone is given by its size in points.
    @Test func largestTextFitsNarrowestPhone() async throws {
        // 375 points without what the list leaves free at its edges.
        let width = 375 - 2 * (Theme.Metrics.narrowEdge - ListMetrics.selectionReach)
        for isSelecting in [false, true] {
            let status = ItemStatus(state: .downloading(percent: 100), mode: .alwaysOffline, source: .own)
            let view = ItemLines {
                if isSelecting { Image(systemName: "circle").font(.system(size: 34)) }
            } picture: {
                Color.white.frame(width: CGFloat(Self.side), height: CGFloat(Self.side))
            } name: {
                Text(verbatim: "Handover protocol.pdf").font(.system(size: 53))
            } details: {
                Group {
                    Text(verbatim: "1.2 MB")
                    StatusLabel(status: StatusText(status, isSynchronized: true))
                }
                .font(.system(size: 44))
            }
            .environment(\.dynamicTypeSize, .accessibility5).environment(\.locale, Locale(identifier: "cs"))
            .foregroundStyle(.white)
            let drawn = try pixels(view, width: width, space: width + 200)
            try await OffscreenRenderer.render(
                view.background(.black), named: "row-largest-text-\(isSelecting)",
                size: CGSize(width: width, height: CGFloat(drawn.height)), languages: ["cs"])
            let all = try ink(drawn, columns: 0..<drawn.width)
            #expect(all.columns.upperBound < Int(width), "selecting: \(isSelecting)")
            #expect(all.rows.lowerBound >= 6 && all.rows.upperBound < drawn.height - 6)
        }
    }
}
#endif
