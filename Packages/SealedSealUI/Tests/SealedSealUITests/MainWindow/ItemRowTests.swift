#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The row of iPhone and iPad: the picture is centered against the name and the details together.
@MainActor @Suite struct ItemRowTests {
    /// Where something is drawn, in points from the top left corner.
    private struct Ink {
        var columns: ClosedRange<Int>
        var rows: ClosedRange<Int>
        var middle: Double { Double(rows.lowerBound + rows.upperBound + 1) / 2 }
    }

    private static let width: CGFloat = 300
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
        _ browser: VaultBrowser, _ entry: CatalogEntry, typeSize: DynamicTypeSize = .large
    ) -> some View {
        ItemRow(model: browser, entry: entry, isSelected: browser.selection.contains(entry.id))
            .environment(\.isTouch, true).environment(\.isNarrow, true)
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

    /// Without the line between the rows, which is at the top.
    private func ink(_ pixels: Pixels, columns: Range<Int>, rows: Range<Int>? = nil) throws -> Ink {
        var found: Ink?
        for row in rows ?? 2..<pixels.height {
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
        _ pixels: Pixels, pictureAt left: Int = 4, _ name: String, sourceLocation: SourceLocation = #_sourceLocation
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
            let mark = Int(NSHostingController(rootView: SelectionMark(isSelected: true)).view.fittingSize.width)
            for item in browser.items {
                let drawn = try pixels(row(browser, item, typeSize: typeSize))
                try expectCentered(drawn, pictureAt: 4 + mark + 12, "selecting \(item.name), \(typeSize)")
                let middle = try ink(drawn, columns: 4..<4 + mark).middle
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
            // The name was next to the picture and the details were under both.
            let before = 20 + max(CGFloat(Self.side), name) + 4 + details
            #expect(abs(found - (20 + max(CGFloat(Self.side), name + 4 + details))) <= 1, "\(item.name)")
            #expect(found >= 44)
            if item.name != Self.longName { #expect(found <= before - 15) }
        }
    }

    @Test func bothLinesStartAtSameEdge() async throws {
        let (service, browser) = try await makeBrowser()
        // The size of the file starts with the same letter as its name.
        _ = try await service.addFile(named: "1 H.txt", content: Data(count: 1000), into: nil)
        await load(browser)
        let drawn = try pixels(row(browser, try #require(browser.items.first)))
        let text = 4 + Self.side + 4..<drawn.width
        let whole = try ink(drawn, columns: text)
        let middle = (whole.rows.lowerBound + whole.rows.upperBound) / 2
        let name = try ink(drawn, columns: text, rows: 2..<middle)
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
        // 375 points without the edges of the list.
        let width: CGFloat = 343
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
            #expect(all.rows.lowerBound >= 8 && all.rows.upperBound < drawn.height - 8)
        }
    }
}
#endif
