#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Synchronization
import Testing

@testable import SealedSealUI

/// The picture the user chooses for a folder: the menu, the sheet, the viewer of a photo and what is drawn. The viewer of
/// a video is in `VideoThumbnailTests`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct FolderPictureTests {
    private final class Calls { var changes = 0 }

    /// "Trips" holds only the folder "Rome" with a photo and a video; "Papers" holds a text.
    private struct Fixture {
        let vault: InMemoryVaultService
        let browser: VaultBrowser
        let trips, rome, papers, photo, video: CatalogEntry
    }

    private func makeFixture() async throws -> Fixture {
        let now = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
        let vault = InMemoryVaultService(password: "a") { now.withLock { $0 } }
        try await vault.unlock(password: "a")
        let trips = try await vault.createFolder(named: "Trips", in: nil)
        let rome = try await vault.createFolder(named: "Rome", in: trips.id)
        let papers = try await vault.createFolder(named: "Papers", in: nil)
        _ = try await vault.addFile(named: "a.txt", content: Data([1]), into: papers.id)
        _ = try await vault.addFile(named: "elsewhere.jpg", content: Data([1]), into: nil)
        let photo = try await vault.addFile(
            named: "old.jpg", content: try ThumbnailTests.thumbnail(shift: 2), into: rome.id)
        now.withLock { $0 += 60 }
        let video = try await vault.addFile(named: "new.mov", content: Data([1]), into: rome.id)
        await vault.setThumbnail(try ThumbnailTests.thumbnail(), of: photo.id)
        await vault.setThumbnail(try ThumbnailTests.thumbnail(shift: 1), of: video.id)
        let browser = VaultBrowser(service: vault, defaults: MemoryDefaults(), onLocked: {})
        await browser.reload()
        return Fixture(
            vault: vault, browser: browser, trips: trips, rome: rome, papers: papers, photo: photo, video: video)
    }

    private func actions(_ entry: CatalogEntry, _ browser: VaultBrowser) -> Set<ItemAction> {
        browser.itemActions(for: [entry], canShareOut: false, isInTrash: false, isTouch: true)
    }

    /// The shift of the sample the folder shows, `nil` without a picture.
    private func shift(_ folder: CatalogEntry, in browser: VaultBrowser) async throws -> Int? {
        guard let image = await browser.thumbnail(of: folder, .row) else { return nil }
        let pixels = try Pixels(image)
        return (0..<4).first { Sample.isShown(in: pixels, shift: $0) }
    }

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    // MARK: Choosing from the folder

    @Test func sourcesAreFromAllSubfoldersNewestFirst() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for folder in [fixture.trips, fixture.rome] {
            let found = await FolderPictures.sources(in: folder.id, of: browser.tree)
            #expect(found.map(\.name) == ["new.mov", "old.jpg"])
        }
        #expect(await FolderPictures.sources(in: fixture.papers.id, of: browser.tree).isEmpty)
        // The others have the action disabled.
        #expect(browser.foldersWithPictureSources == [fixture.trips.id, fixture.rome.id])
        await browser.moveToTrash([fixture.rome.id])
        #expect(browser.foldersWithPictureSources.isEmpty)
    }

    /// A vault of a realistic size, folders deep in each other included.
    @Test func sourcesAreFoundInLargeVault() async throws {
        func entry(_ name: String, _ kind: EntryKind, in parent: FileID?) -> PlacedEntry {
            let entry = CatalogEntry(
                id: FileID(), parentID: parent, name: name, kind: kind, layout: nil, createdAt: .now, modifiedAt: .now)
            return PlacedEntry(entry: entry, parent: parent)
        }
        var tree: [PlacedEntry] = []
        for _ in 0..<500 {
            tree.append(entry("a", .folder, in: tree.last?.entry.id))
        }
        let folders = tree
        for index in 0..<20_000 { tree.append(entry("b", .photo, in: folders[index % 500].entry.id)) }
        let first = try #require(folders.first).entry.id
        #expect(await FolderPictures.sources(in: first, of: tree).count == 20_000)
        #expect(FolderPictures.foldersWithSources(in: tree).count == 500)
    }

    @Test func pictureIsChosenReplacedAndRemoved() async throws {
        let fixture = try await makeFixture()
        let (browser, trips) = (fixture.browser, fixture.trips)
        #expect(actions(trips, browser).contains(.choosePicture))
        #expect(!actions(trips, browser).contains(.removePicture))
        #expect(actions(fixture.photo, browser).isDisjoint(with: [.choosePicture, .removePicture]))

        await browser.setPicture(of: trips.id, from: fixture.photo.id)
        #expect(try await shift(trips, in: browser) == 0)
        #expect(actions(trips, browser).contains(.removePicture))
        #expect(!actions(fixture.rome, browser).contains(.removePicture))
        await browser.setPicture(of: trips.id, from: fixture.video.id)
        #expect(try await shift(trips, in: browser) == 1)

        // It is a copy.
        await browser.moveToTrash([fixture.video.id])
        await browser.deletePermanently([fixture.video.id])
        #expect(try await shift(trips, in: browser) == 1)

        await browser.setPicture(of: trips.id, from: nil)
        #expect(try await shift(trips, in: browser) == nil)
        // The row asks the memory first.
        #expect(browser.thumbnails.cached(trips.id, .row) == nil)
        #expect(!actions(trips, browser).contains(.removePicture))
        #expect(browser.problem == nil)
    }

    @Test func fileWithoutThumbnailChangesNothing() async throws {
        let fixture = try await makeFixture()
        await fixture.browser.setPicture(of: fixture.trips.id, from: fixture.photo.id)
        await fixture.vault.setThumbnail(nil, of: fixture.video.id)
        await fixture.browser.setPicture(of: fixture.trips.id, from: fixture.video.id)
        #expect(fixture.browser.problem == .vault(.sourceUnreadable))
        #expect(try await shift(fixture.trips, in: fixture.browser) == 0)
    }

    /// The catalog does not change, so nothing is loaded again.
    @Test func pictureFromAnotherDeviceCanBeRemoved() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await fixture.vault.setThumbnail(try ThumbnailTests.thumbnail(), of: fixture.trips.id)
        browser.thumbnailVersion = 1
        try await wait { actions(fixture.trips, browser).contains(.removePicture) }
        await fixture.vault.setThumbnail(nil, of: fixture.trips.id)
        browser.replacedThumbnailVersion = 1
        try await wait { !actions(fixture.trips, browser).contains(.removePicture) }
        #expect(browser.revision == 1)
    }

    @Test func lockForgetsPictures() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.setPicture(of: fixture.trips.id, from: fixture.photo.id)
        _ = await browser.thumbnail(of: fixture.trips, .row)
        browser.lock()
        #expect(browser.foldersWithPicture.isEmpty && browser.foldersWithPictureSources.isEmpty)
        #expect(browser.thumbnails.cached(fixture.trips.id, .row) == nil)
        #expect(await browser.thumbnail(of: fixture.trips, .row) == nil)
        browser.updateFoldersWithPicture()
        await browser.pictureQuery?.value
        #expect(browser.foldersWithPicture.isEmpty)
    }

    // MARK: Choosing from an open photo

    private func open(_ entry: CatalogEntry, in vault: InMemoryVaultService, _ calls: Calls) async -> ViewerModel {
        let model = ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {}, onLocked: {},
            onThumbnailChange: { calls.changes += 1 })
        #expect(!model.canUseAsFolderPicture)
        await model.load()
        return model
    }

    @Test func openPhotoBecomesPictureOfItsFolder() async throws {
        let fixture = try await makeFixture()
        let calls = Calls()
        let model = await open(fixture.photo, in: fixture.vault, calls)
        #expect(model.canUseAsFolderPicture)
        await model.useAsFolderPicture()
        #expect(model.thumbnailNotice == .folderSaved && calls.changes == 1)
        // Only the folder it lies in, and from the photo itself.
        #expect(try await shift(fixture.rome, in: fixture.browser) == 2)
        #expect(try await shift(fixture.trips, in: fixture.browser) == nil)

        // The viewer does not know yet.
        try await fixture.vault.moveToTrash(fixture.trips.id)
        await model.useAsFolderPicture()
        #expect(model.thumbnailNotice == .folderFailed && calls.changes == 1)
        #expect(!model.canUseAsFolderPicture)
        model.close()
        #expect(!model.offersFolderPicture && model.thumbnailNotice == nil)
    }

    @Test func photoAtTopLevelHasNoFolder() async throws {
        let fixture = try await makeFixture()
        let photo = try await fixture.vault.addFile(named: "top.jpg", content: try ThumbnailTests.thumbnail())
        let model = await open(photo, in: fixture.vault, Calls())
        #expect(model.photo != nil && !model.offersFolderPicture && !model.canUseAsFolderPicture)
        // Another device moves it.
        _ = try await fixture.vault.move(photo.id, into: fixture.papers.id)
        await model.refresh()
        #expect(model.canUseAsFolderPicture)
        model.close()
    }

    // MARK: Drawing

    private func draw(_ view: some View, width: CGFloat, height: CGFloat) -> NSView {
        let host = NSHostingView(
            rootView: view.frame(width: width, height: height).background(Color(red: 1, green: 0, blue: 1))
                .environment(\.colorScheme, .dark))
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        return host
    }

    @Test(arguments: [28, 36, 72]) func smallFolderStandsInTheCorner(side: Int) throws {
        let image = try PhotoDecoder.decode(ThumbnailTests.thumbnail(), maximumSide: 384)
        let view = FolderPictureView(image: image, side: CGFloat(side))
        let pixels = try Pixels(pointsOf: draw(view, width: CGFloat(side), height: CGFloat(side)))
        let magenta = Pixels.RGB(red: 1, green: 0, blue: 1)
        let unit = Double(side) / 32.8
        let top = (Double(side) - 27.2 * unit) / 2
        /// In the units of the icon, from the corner of the picture.
        func color(_ left: Double, _ height: Double) -> Pixels.RGB {
            pixels[Int(left * unit), Int(top + height * unit)]
        }
        #expect(Sample.isColor(0, color(8, 6)) && Sample.isColor(1, color(24, 6)) && Sample.isColor(2, color(8, 20)))
        // The front of the folder, and the background around it instead of the picture.
        #expect(color(26, 23).distance(to: .init(red: 0.51, green: 0.88, blue: 0.84)) < 0.15)
        #expect(color(18.5, 23).distance(to: magenta) < 0.6)
        #expect(color(0.2, 0.2).distance(to: magenta) < 0.6)
    }

    @Test(arguments: [Thumbnails.Size.row, .tile]) func trashKeepsIcon(_ size: Thumbnails.Size) async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.setPicture(of: fixture.trips.id, from: fixture.photo.id)
        #expect(await browser.thumbnail(of: fixture.trips, size) != nil)
        func showsPicture() throws -> Bool {
            let view = ItemPicture(model: browser, entry: fixture.trips, size: size)
            return try Pixels(pointsOf: draw(view, width: 96, height: 96)).all.contains { Sample.isColor(0, $0) }
        }
        #expect(try showsPicture())
        await browser.moveToTrash([fixture.trips.id])
        await browser.go(to: .trash)
        #expect(try !showsPicture())
        await browser.restore([fixture.trips.id])
        await browser.go(to: .folder(nil))
        #expect(try showsPicture())
    }

    @Test func textsAreInBothLanguages() throws {
        #expect(NSImage(systemSymbolName: ThumbnailButton.folderIcon, accessibilityDescription: nil) != nil)
        for (text, czech) in [
            (LocalizedStringResource.mainWindow("Choose Picture…"), "Vybrat náhled…"),
            (.mainWindow("Remove Picture"), "Odebrat náhled"),
            (.mainWindow("Choose a Picture"), "Vybrat náhled"),
            (.mainWindow("No photos or videos"), "Žádné fotky ani videa"),
            (.viewers("Use as Folder Picture"), "Použít jako náhled složky"),
            (ViewerModel.ThumbnailNotice.folderSaved.text, "Náhled složky byl změněn."),
            (
                ViewerModel.ThumbnailNotice.folderFailed.text,
                "Náhled složky se nepodařilo změnit. Zkuste to znovu."
            ),
        ] {
            #expect(try StringCatalogTests.text(text, in: "cs") == czech)
        }
    }

    // MARK: Look

    /// A drawing like a photo, `brightness` from 0 to 1.
    private func scenery(_ brightness: Double, isTall: Bool = false) throws -> Data {
        let size = isTall ? CGSize(width: 384, height: 512) : CGSize(width: 512, height: 384)
        let context = try #require(
            CGContext(
                data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        func fill(_ color: Pixels.RGB, _ path: CGPath) {
            context.setFillColor(
                CGColor(
                    srgbRed: color.red * brightness, green: color.green * brightness, blue: color.blue * brightness,
                    alpha: 1))
            context.addPath(path)
            context.fillPath()
        }
        fill(.init(red: 0.8, green: 0.92, blue: 1), CGPath(rect: CGRect(origin: .zero, size: size), transform: nil))
        fill(
            .init(red: 1, green: 0.95, blue: 0.7),
            CGPath(ellipseIn: CGRect(x: 90, y: size.height - 140, width: 80, height: 80), transform: nil))
        let hills = CGMutablePath()
        hills.addLines(between: [
            .zero, CGPoint(x: 0, y: 120), CGPoint(x: 170, y: 250), CGPoint(x: 260, y: 150), CGPoint(x: 360, y: 230),
            CGPoint(x: size.width, y: 90), CGPoint(x: size.width, y: 0),
        ])
        fill(.init(red: 0.55, green: 0.7, blue: 0.5), hills)
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(target))
        return data as Data
    }

    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func renderings() async throws {
        let fixture = try await makeFixture()
        let (vault, browser) = (fixture.vault, fixture.browser)
        for (name, brightness) in [("Light", 1.0), ("Dark", 0.18), ("Medium", 0.6)] {
            let folder = try await vault.createFolder(named: name, in: nil)
            await vault.setThumbnail(try scenery(brightness), of: folder.id)
        }
        for index in 0..<14 {
            let name = index % 4 == 1 ? "\(index).mov" : "\(index).jpg"
            let file = try await vault.addFile(named: name, content: Data([1]), into: fixture.rome.id)
            let picture = try scenery(1 - Double(index % 5) * 0.2, isTall: index % 3 == 0)
            await vault.setThumbnail(index == 6 ? nil : picture, of: file.id)
        }
        await browser.reload()
        let dark = try #require(browser.items.first { $0.name == "Dark" })
        browser.select(dark.id)
        let sizes = HStack(spacing: 24) {
            ForEach(browser.items.filter { ["Light", "Dark", "Medium"].contains($0.name) }, id: \.id) { entry in
                ForEach([28, 36, 72], id: \.self) { side in
                    if let image = browser.thumbnails.cached(entry.id, .tile) {
                        FolderPictureView(image: image, side: side)
                    }
                }
            }
        }
        for entry in browser.items { _ = await browser.thumbnail(of: entry, .tile) }
        try await OffscreenRenderer.render(
            VStack(spacing: 0) {
                sizes.padding(20).background(Theme.Colors.background)
                sizes.padding(20).background(Theme.Colors.rowSelection)
            }, named: "folder-1-sizes", size: CGSize(width: 760, height: 260), languages: ["en"])
        for (name, layout) in [("list", MainWindowView.ItemLayout.list), ("grid", .grid)] {
            let view = MainWindowView(model: browser, layout: .constant(layout)).environment(AutoLock {})
            try await OffscreenRenderer.render(
                view, named: "folder-2-mac-\(name)", size: CGSize(width: 860, height: 560), languages: ["cs"])
            try await OffscreenRenderer.render(
                view.environment(\.isTouch, true).environment(\.isNarrow, true),
                named: "folder-2-iphone-\(name)", size: CGSize(width: 375, height: 667), languages: ["cs"])
        }
        let sheet = PictureSheet(model: browser, folder: fixture.trips.id) { _ in }
        try await OffscreenRenderer.render(
            sheet, named: "folder-3-sheet-mac", size: CGSize(width: 560, height: 500), languages: ["cs"])
        try await OffscreenRenderer.render(
            sheet.environment(\.isTouch, true).environment(\.isNarrow, true),
            named: "folder-3-sheet-iphone", size: CGSize(width: 375, height: 620), languages: ["cs"])

        let photo = try await vault.addFile(
            named: "dovolena-v-rime-2026.jpg", content: try scenery(1), into: fixture.rome.id)
        await vault.setSynchronized(true)
        let model = await open(photo, in: vault, Calls())
        model.noticeDuration = .seconds(60)
        await model.useAsFolderPicture()
        try await OffscreenRenderer.render(
            ViewerView(model: model), named: "folder-4-photo-mac", size: CGSize(width: 860, height: 560),
            languages: ["cs"])
        let phone = await open(photo, in: vault, Calls())
        phone.noticeDuration = .seconds(60)
        await phone.useAsFolderPicture()
        try await OffscreenRenderer.render(
            ViewerView(model: phone).environment(\.isTouch, true).environment(\.isNarrow, true),
            named: "folder-4-photo-iphone", size: CGSize(width: 375, height: 667), languages: ["cs"])
    }
}
#endif
