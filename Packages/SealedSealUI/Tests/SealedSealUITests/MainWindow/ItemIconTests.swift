#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The colored icons, drawn into an image without a window.
@MainActor @Suite struct ItemIconTests {
    private static let margin = 6

    private func entry(_ name: String, _ kind: EntryKind) -> CatalogEntry {
        CatalogEntry(
            id: FileID(), parentID: nil, name: name, kind: kind, layout: nil, createdAt: .now, modifiedAt: .now)
    }

    /// Draws the view on black, `scale` pixels for a point.
    private func pixels(_ view: some View, size: CGSize, scale: Int, background: Color = .black) throws -> Pixels {
        let host = NSHostingView(
            rootView: view.frame(width: size.width, height: size.height).background(background)
                .environment(\.colorScheme, .dark))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try Pixels(try #require(bitmap.cgImage))
    }

    private func icon(_ icon: ItemIcon, side: Int = 36, scale: Int = 2, background: Color = .black) throws -> Pixels {
        let whole = side + 2 * Self.margin
        return try pixels(
            ItemIconView(icon: icon, side: CGFloat(side)), size: CGSize(width: whole, height: whole), scale: scale,
            background: background)
    }

    /// Where something is drawn, in points.
    private func ink(_ pixels: Pixels, scale: Int) throws -> CGRect {
        let found = (0..<pixels.width * pixels.height).filter {
            pixels[$0 % pixels.width, $0 / pixels.width].luminance > 0.12
        }
        let columns = found.map { $0 % pixels.width }
        let (left, right) = (try #require(columns.min()), try #require(columns.max()))
        let (top, bottom) = (try #require(found.first) / pixels.width, try #require(found.last) / pixels.width)
        let scale = CGFloat(scale)
        return CGRect(
            x: CGFloat(left) / scale, y: CGFloat(top) / scale, width: CGFloat(right - left + 1) / scale,
            height: CGFloat(bottom - top + 1) / scale)
    }

    // MARK: Choice

    @Test(arguments: [
        ("Folder.zip", EntryKind.folder, ItemIcon.folder), ("a.jpg", .photo, .picture), ("a.mov", .video, .video),
        ("a.pdf", .pdf, .pdf), ("a.txt", .text, .document), ("a.gif", .other, .picture), ("a.avi", .other, .video),
        ("a.mp3", .other, .sound), ("a.zip", .other, .archive), ("a.docx", .other, .document),
        ("a.qqq", .other, .other),
        ("Makefile", .other, .other),
    ])
    func iconIsOfItsSort(name: String, kind: EntryKind, icon: ItemIcon) {
        #expect(ItemIcon(entry(name, kind)) == icon)
    }

    @Test func everyIconLooksDifferent() throws {
        for side in [28, 36] {
            let drawn = try ItemIcon.allCases.map { try icon($0, side: side, scale: 1).all }
            for first in drawn.indices {
                for second in drawn.indices where second > first {
                    let changed = zip(drawn[first], drawn[second]).count { $0.distance(to: $1) > 0.2 }
                    #expect(changed >= 20, "\(ItemIcon.allCases[first]), \(ItemIcon.allCases[second]): \(changed)")
                }
            }
        }
    }

    // MARK: Place

    @Test(arguments: [1, 2]) func iconIsWhereThumbnailIs(scale: Int) async throws {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made up")
        _ = try await service.createFolder(named: "Folder", in: nil)
        for name in ["a.jpg", "b.mov", "c.pdf", "d.txt", "e.zip", "f.m4a", "g.docx", "h"] {
            _ = try await service.addFile(named: name, content: Data(count: 10), into: nil)
        }
        let pictured = try await service.addFile(named: "pictured.jpg", content: Data(count: 10), into: nil)
        await service.setThumbnail(try ThumbnailTests.thumbnail(), of: pictured.id)
        let browser = VaultBrowser(service: service, onLocked: {})
        await browser.reload()
        #expect(await browser.thumbnail(of: pictured, .row) != nil)

        for isTouch in [true, false] {
            let whole = ItemPicture.rowSide(isTouch: isTouch) + 2 * CGFloat(Self.margin)
            func place(_ entry: CatalogEntry) throws -> CGRect {
                let view = ItemPicture(model: browser, entry: entry, size: .row).environment(\.isTouch, isTouch)
                return try ink(pixels(view, size: CGSize(width: whole, height: whole), scale: scale), scale: scale)
            }
            let thumbnail = try place(pictured)
            for item in browser.items where item.id != pictured.id {
                let found = try place(item)
                #expect(thumbnail.insetBy(dx: -0.01, dy: -0.01).contains(found), "\(item.name), \(found)")
                #expect(abs(max(found.width, found.height) - thumbnail.width) <= 1, "\(item.name), \(found)")
                #expect(abs(found.midY - thumbnail.midY) <= 1, "\(item.name), \(found)")
                if isTouch {
                    #expect(abs(found.minX - thumbnail.minX) <= 1, "\(item.name), \(found)")
                } else {
                    #expect(abs(found.midX - thumbnail.midX) <= 1, "\(item.name), \(found)")
                }
            }
        }
    }

    @Test func iconInGridIsLargerThanSymbolWas() async throws {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made up")
        _ = try await service.createFolder(named: "Folder", in: nil)
        _ = try await service.addFile(named: "a.zip", content: Data(count: 10), into: nil)
        let browser = VaultBrowser(service: service, onLocked: {})
        await browser.reload()
        for item in browser.items {
            let view = ItemPicture(model: browser, entry: item, size: .tile)
            let found = try ink(pixels(view, size: CGSize(width: 124, height: 96), scale: 1), scale: 1)
            #expect(max(found.width, found.height) >= 60, "\(item.name), \(found)")
            #expect(abs(found.midX - 62) <= 1 && abs(found.midY - 48) <= 1, "\(item.name), \(found)")
        }
    }

    // MARK: Look

    /// A scaled picture would have a soft edge over several pixels.
    @Test(arguments: [1, 2, 3]) func edgesAreSharp(scale: Int) throws {
        for shape in [ItemIcon.folder, .other] {
            for side in [28, 36, 72] {
                let drawn = try icon(shape, side: side, scale: scale)
                let row = (0..<drawn.width / 2).map { drawn[$0, drawn.height * 2 / 3].luminance }
                let inside = try #require(row.last)
                let soft = row.count { $0 > 0.02 && $0 < inside * 0.9 }
                #expect(soft <= 1, "\(shape), \(side): \(soft)")
            }
        }
    }

    @Test func colorsAreOfDesign() throws {
        let folder = try icon(.folder)
        // The back in the tab, and the front.
        #expect(folder.color(atX: 0.25, y: 0.26).distance(to: .init(red: 0.3, green: 0.71, blue: 0.68)) < 0.08)
        #expect(folder.color(atX: 0.5, y: 0.6).distance(to: .init(red: 0.51, green: 0.88, blue: 0.84)) < 0.08)
        let file = try icon(.other)
        #expect(file.color(atX: 0.35, y: 0.3).distance(to: .init(red: 0.96, green: 0.97, blue: 0.98)) < 0.08)
        #expect(file.all.contains { $0.distance(to: .init(red: 0.18, green: 0.6, blue: 0.57)) < 0.05 })
    }

    @Test func iconsAreReadable() throws {
        func luminance(_ color: Color) -> Double {
            let color = color.resolve(in: EnvironmentValues())
            return Pixels.RGB(red: Double(color.red), green: Double(color.green), blue: Double(color.blue)).luminance
        }
        func contrast(_ first: Color, _ second: Color) -> Double {
            let values = [luminance(first), luminance(second)].sorted()
            return (values[1] + 0.05) / (values[0] + 0.05)
        }
        typealias Colors = Theme.ItemIcons
        for background in [Theme.Colors.background, Theme.Colors.rowSelection, Theme.Colors.control] {
            for stop in Colors.folderBack.stops + Colors.folderFront.stops + Colors.sheet.stops {
                #expect(contrast(stop.color, background) >= 3)
            }
        }
        for stop in Colors.sheet.stops {
            #expect(contrast(Colors.sign, stop.color) >= 2.5)
            #expect(contrast(Colors.signWithIncreasedContrast, stop.color) >= 4.5)
        }
    }

    @Test func dragPictureShowsIcon() throws {
        let entries = [entry("Folder", .folder), entry("a.zip", .other), entry("b.zip", .other)]
        for count in 1...3 {
            let drawn = try pixels(
                DragPicture(entries: Array(entries.prefix(count))), size: CGSize(width: 140, height: 70), scale: 1)
            #expect(drawn.all.contains { $0.distance(to: .init(red: 0.51, green: 0.88, blue: 0.84)) < 0.1 }, "\(count)")
        }
    }

    /// For looking at the icons; see `OffscreenRenderer`.
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func renderings() async throws {
        let sheet = VStack(alignment: .leading, spacing: 20) {
            ForEach([28, 36, 72], id: \.self) { side in
                HStack(spacing: 16) {
                    ForEach(ItemIcon.allCases, id: \.self) { ItemIconView(icon: $0, side: CGFloat(side)) }
                }
            }
            HStack(spacing: 16) {
                DragPicture(entries: [entry("a", .folder)])
                DragPicture(entries: [entry("a", .folder), entry("b.zip", .other), entry("c.zip", .other)])
                DragPicture(entries: [entry("b.zip", .other), entry("c.zip", .other)])
            }
        }
        try await OffscreenRenderer.render(
            sheet.padding(20).background(Theme.Colors.background), named: "icons",
            size: CGSize(width: 720, height: 300), languages: ["en"])
    }
}
#endif
