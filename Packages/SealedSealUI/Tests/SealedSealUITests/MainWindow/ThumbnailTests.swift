#if os(macOS)
import AppKit
import ImageIO
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import SealedSealUI

/// Loading thumbnails, and what the list and the grid really draw, without a window.
@MainActor @Suite(.serialized) struct ThumbnailTests {
    /// A JPEG like the ones the storage makes, with the colors of `Sample`.
    nonisolated static func thumbnail(width: Int = 512, height: Int = 384, shift: Int = 0) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        Sample.draw(in: context, size: CGSize(width: width, height: height), shift: shift)
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(target))
        return data as Data
    }

    /// A thumbnail source that counts its work and can hold it.
    private actor Source {
        private(set) var requested: [FileID] = []
        private(set) var running = 0
        private(set) var mostRunning = 0
        private var isHeld = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private let data: Data?

        init(_ data: Data?) { self.data = data }

        func hold() { isHeld = true }

        func release() {
            isHeld = false
            waiters.forEach { $0.resume() }
            waiters = []
        }

        func read(_ id: FileID) async -> Data? {
            requested.append(id)
            running += 1
            mostRunning = max(mostRunning, running)
            if isHeld { await withCheckedContinuation { waiters.append($0) } }
            running -= 1
            return data
        }
    }

    private func waitUntil(
        at location: SourceLocation = #_sourceLocation, _ condition: () async -> Bool
    ) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < end {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing happened in time", sourceLocation: location)
    }

    // MARK: Loading

    @Test func loadsScaledDownAndOnlyOnce() async throws {
        let source = Source(try Self.thumbnail())
        let thumbnails = Thumbnails { await source.read($0) }
        let id = FileID()
        #expect(thumbnails.cached(id, .row) == nil)
        let image = try #require(try await thumbnails.load(id, .row))
        #expect(image.width == 160 && image.height == 120)
        #expect(Sample.isShown(in: try Pixels(image)))
        #expect(thumbnails.cached(id, .row) === image)
        #expect(try await thumbnails.load(id, .row) === image)
        #expect(await source.requested == [id])
        #expect(try await thumbnails.load(id, .tile)?.width == 384)
    }

    @Test func missingAndDamagedThumbnailsAreNoError() async throws {
        for data in [nil, Data(), Data("not a picture".utf8), try Self.thumbnail().prefix(100)] {
            #expect(try await Thumbnails { _ in data }.load(FileID(), .tile) == nil)
        }
    }

    @Test func cacheForgetsTheLeastRecentlyUsed() async throws {
        let data = try Self.thumbnail(width: 160, height: 160)
        let thumbnails = Thumbnails(limit: 3 * 160 * 160 * 4 + 1000) { _ in data }
        let ids = (0..<4).map { _ in FileID() }
        for id in ids.prefix(3) { _ = try await thumbnails.load(id, .row) }
        #expect(thumbnails.cached(ids[0], .row) != nil)
        _ = try await thumbnails.load(ids[3], .row)
        #expect(ids.map { thumbnails.cached($0, .row) != nil } == [true, false, true, true])
        #expect(thumbnails.cost <= thumbnails.limit)
    }

    /// A fast scroll leaves nothing but the running work behind.
    @Test func cancelledRequestsAreNeverRead() async throws {
        let source = Source(try Self.thumbnail())
        await source.hold()
        let thumbnails = Thumbnails { await source.read($0) }
        let scrolledOver = (0..<200).map { _ in Task { try await thumbnails.load(FileID(), .row) } }
        try await waitUntil { await source.running == Thumbnails.concurrentLoads }
        scrolledOver.forEach { $0.cancel() }
        let visible = FileID()
        let load = Task { try await thumbnails.load(visible, .row) }
        await source.release()
        #expect(try await load.value != nil)
        for task in scrolledOver { _ = try await task.value }
        #expect(await source.requested.count == Thumbnails.concurrentLoads + 1)
        #expect(await source.mostRunning == Thumbnails.concurrentLoads)
    }

    @Test func lockWipesCacheAndDropsRunningLoads() async throws {
        let vault = InMemoryVaultService()
        _ = try await vault.createVault(password: "made up")
        let entry = try await vault.addFile(named: "a.jpg", content: Data([1]))
        await vault.setThumbnail(try Self.thumbnail(), of: entry.id)
        let browser = VaultBrowser(service: vault, onLocked: {})
        await browser.reload()
        #expect(await browser.thumbnail(of: entry, .row) != nil)
        #expect(browser.thumbnails.cost > 0)
        browser.lock()
        #expect(browser.thumbnails.cost == 0)
        #expect(browser.thumbnails.cached(entry.id, .row) == nil)
        #expect(await browser.thumbnail(of: entry, .row) == nil)

        let source = Source(try Self.thumbnail())
        await source.hold()
        let thumbnails = Thumbnails { await source.read($0) }
        let load = Task { try await thumbnails.load(entry.id, .row) }
        try await waitUntil { await source.running == 1 }
        thumbnails.close()
        await source.release()
        #expect(try await load.value == nil)
        #expect(thumbnails.cost == 0)
    }

    @Test func lockedVaultClosesBrowser() async throws {
        let vault = InMemoryVaultService()
        _ = try await vault.createVault(password: "made up")
        let entry = try await vault.addFile(named: "a.jpg", content: Data([1]))
        let browser = VaultBrowser(service: vault, onLocked: {})
        await browser.reload()
        await vault.lock()
        #expect(await browser.thumbnail(of: entry, .row) == nil)
        #expect(browser.isLocked)
    }

    // MARK: Drawing

    private func host(_ view: some View, width: CGFloat = 900, height: CGFloat = 600) -> NSView {
        let host = NSHostingView(
            rootView: view.environment(\.colorScheme, .dark).environment(AutoLock {})
                .frame(width: width, height: height).background(Theme.Colors.background))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// Whether any of the colors of the sample is seen.
    private func showsSample(_ view: NSView) throws -> Bool {
        let pixels = try Pixels(pointsOf: view)
        // Quick without optimization, and still finer than the edge of 6 points that the mark of a video leaves free in
        // the smallest picture. With 10 all the points could be in the mark, depending on where the row is.
        for row in stride(from: 0, to: pixels.height, by: 5) {
            for column in stride(from: 0, to: pixels.width, by: 5) {
                let color = pixels[column, row]
                if Sample.colors.contains(where: { $0.distance(to: color) < 0.2 }) { return true }
            }
        }
        return false
    }

    @Test(arguments: [false, true]) func thumbnailIsShownUntilCoverOrLock(isGrid: Bool) async throws {
        let vault = InMemoryVaultService(password: "made up")
        let model = AppModel(service: vault)
        await model.start()
        guard case .locked(let unlock) = model.phase else { return #expect(Bool(false)) }
        unlock.password = "made up"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { return #expect(Bool(false)) }
        let file = try await vault.addFile(named: "a.mov", content: Data([1]))
        await browser.reload()
        let layout = isGrid ? MainWindowView.ItemLayout.grid : .list
        let without = host(MainWindowView(model: browser, layout: .constant(layout)))
        try await Task.sleep(for: .milliseconds(200))
        #expect(try !showsSample(without))

        await vault.setThumbnail(try Self.thumbnail(), of: file.id)
        let items = host(
            MainWindowView(model: browser, layout: .constant(layout)).modifier(CoverFollowing(model: model)))
        try await waitUntil { (try? showsSample(items)) == true }
        model.isCovered = true
        try await waitUntil { (try? showsSample(items)) == false }
        model.isCovered = false
        try await waitUntil { (try? showsSample(items)) == true }
        await model.lock()
        try await waitUntil { (try? showsSample(items)) == false }
    }

    /// The sync shows the items first; their thumbnails arrive later and change nothing in the catalog.
    @Test(arguments: [false, true]) func lateThumbnailIsShown(isGrid: Bool) async throws {
        let vault = InMemoryVaultService(password: "made up")
        let model = AppModel(service: vault)
        await model.start()
        guard case .locked(let unlock) = model.phase else { return #expect(Bool(false)) }
        unlock.password = "made up"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { return #expect(Bool(false)) }
        let file = try await vault.addFile(named: "a.mov", content: Data([1]))
        var state = SyncState()
        (state.phase, state.catalogVersion) = (.fetching, 1)
        vault.setSyncState(state)
        try await waitUntil { browser.items.count == 1 }
        let loads = browser.revision
        let items = host(MainWindowView(model: browser, layout: .constant(isGrid ? .grid : .list)))
        // The window loads everything once more, and then the row asks for what it shows.
        try await waitUntil { browser.revision > loads && browser.currentStatuses.contains(file.id) }
        #expect(try !showsSample(items))
        let revision = browser.revision

        await vault.setThumbnail(try Self.thumbnail(), of: file.id)
        state.thumbnailVersion = 1
        vault.setSyncState(state)
        try await waitUntil { (try? showsSample(items)) == true }

        // Another device chose another one.
        let plain = try #require(
            CGContext(
                data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        try await vault.setThumbnail(plain, of: file.id)
        state.replacedThumbnailVersion = 1
        vault.setSyncState(state)
        try await waitUntil { (try? showsSample(items)) == false }
        // And this one the first one again.
        await vault.setThumbnail(try Self.thumbnail(), of: file.id)
        browser.thumbnailsDidChange()
        try await waitUntil { (try? showsSample(items)) == true }
        #expect(browser.revision == revision)
    }

    private struct CoverFollowing: ViewModifier {
        let model: AppModel
        func body(content: Content) -> some View { content.modifier(PrivacyCover(model: model)) }
    }

    @Test func dragImageHasNoThumbnail() async throws {
        let entry = CatalogEntry(
            id: FileID(), parentID: nil, name: "a.jpg", kind: .photo, layout: nil, createdAt: .now, modifiedAt: .now)
        #expect(try !showsSample(host(DragPicture(entries: [entry]), width: 120, height: 60)))
    }

    // MARK: Large folder

    /// Jumps through 10,000 made-up files; only what was on the screen may be read.
    ///
    /// The suite shares the main actor with others, so this draws as little as it can.
    @Test(arguments: [false, true]) func largeFolderLoadsOnlyWhatIsVisible(isGrid: Bool) async throws {
        let vault = InMemoryVaultService()
        _ = try await vault.createVault(password: "made up")
        let hooked = HookedVault(vault)
        let entries = (0..<10_000).map {
            CatalogEntry(
                id: FileID(), parentID: nil, name: "\($0).jpg", kind: .photo,
                layout: ChunkLayout(chunkSize: 1024, plaintextLength: 10), createdAt: .now, modifiedAt: .now)
        }
        await hooked.setMadeUpItems(entries, thumbnail: try Self.thumbnail())
        let browser = VaultBrowser(service: hooked, onLocked: {})
        await browser.reload()
        let host = host(MainWindowView(model: browser, layout: .constant(isGrid ? .grid : .list)))
        // Never shown; without a window a scroll view does not scroll.
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let size = isGrid ? Thumbnails.Size.tile : .row
        try await waitUntil { browser.thumbnails.cached(entries[0].id, size) != nil }
        try await Task.sleep(for: .milliseconds(300))
        let first = await hooked.thumbnailCount
        #expect(first < 100, "\(first)")

        // The list follows the keyboard, as in the app.
        let jumps = [2000, 4000, 6000, 8000]
        for index in jumps {
            #expect(browser.thumbnails.cached(entries[index].id, size) == nil)
            browser.select(entries[index].id)
            host.layoutSubtreeIfNeeded()
            try await waitUntil { browser.thumbnails.cached(entries[index].id, size) != nil }
        }
        try await Task.sleep(for: .milliseconds(300))
        let all = await hooked.thumbnailCount
        #expect(all > first)
        #expect(all < first + jumps.count * 50, "\(first) and then \(all)")
        try await waitUntil { (try? showsSample(host)) == true }
    }

    private struct WeakImage {
        weak var image: CGImage?
    }

    /// Nothing but the cache holds pictures that were scrolled over, so its limit is the limit of the memory.
    @Test func forgottenThumbnailsAreReleased() async throws {
        #expect(Thumbnails { _ in nil }.limit == 64 << 20)
        let data = try Self.thumbnail()
        let thumbnails = Thumbnails(limit: 1 << 20) { _ in data }
        var images: [WeakImage] = []
        for _ in 0..<100 { images.append(WeakImage(image: try await thumbnails.load(FileID(), .row))) }
        #expect(thumbnails.cost <= thumbnails.limit)
        let kept = thumbnails.limit / (160 * 120 * 4)
        try await waitUntil { images.count { $0.image != nil } <= kept }
        #expect(images.last?.image != nil)
        thumbnails.close()
        try await waitUntil { images.allSatisfy { $0.image == nil } }
    }
}
#endif
