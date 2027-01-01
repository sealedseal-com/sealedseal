#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

@MainActor @Suite(.timeLimit(.minutes(1))) struct ItemsDragTests {
    @MainActor private final class Log {
        var names: [String] = []
    }

    /// Photos, a.pdf, b.txt, c.jpg with made-up content, and a folder of this test outside of the vault.
    @MainActor private final class Fixture {
        let service: InMemoryVaultService
        let hooked: HookedVault
        let browser: VaultBrowser
        let photos: CatalogEntry
        let files: [CatalogEntry]
        private let log = Log()
        var opened: [String] { log.names }
        let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)

        init() async throws {
            service = InMemoryVaultService()
            _ = try await service.createVault(password: "made-up password")
            photos = try await service.createFolder(named: "Photos", in: nil)
            var files: [CatalogEntry] = []
            for (index, name) in ["a.pdf", "b.txt", "c.jpg"].enumerated() {
                files.append(try await service.addFile(named: name, content: Data(repeating: 7, count: index + 1)))
            }
            self.files = files
            hooked = HookedVault(service)
            browser = VaultBrowser(service: hooked, onOpenFile: { [log] in log.names.append($0.name) }, onLocked: {})
            await browser.reload()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        var written: [String] {
            get throws { try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() }
        }

        /// What another app does with a dropped file. Returns whether it got it.
        func receive(_ entry: CatalogEntry, of drag: ItemsDrag) -> Task<Bool, Never> {
            let provider = FilePromise(id: entry.id, type: .data, drag: drag)
            let target = directory.appending(path: drag.filePromiseProvider(provider, fileNameForType: ""))
            return Task {
                do { try await drag.write(entry.id, to: target) } catch { return false }
                return true
            }
        }

        func waitForQuestion() async throws {
            try await wait(for: "the question") { self.browser.exportQuestion != nil }
        }

        /// Fails instead of waiting for something that never comes.
        func wait(
            for what: Comment, at location: SourceLocation = #_sourceLocation, until condition: () -> Bool
        ) async throws {
            let end = ContinuousClock.now + .seconds(10)
            while !condition() {
                try #require(ContinuousClock.now < end, "Waited too long for \(what)", sourceLocation: location)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    // MARK: Export

    @Test func oneQuestionExportsAllFiles() async throws {
        let fixture = try await Fixture()
        let browser = fixture.browser
        let drag = try #require(browser.startDrag(of: fixture.files))
        let received = fixture.files.map { fixture.receive($0, of: drag) }
        drag.end(with: .copy)
        try await fixture.waitForQuestion()
        #expect(browser.exportQuestion === drag && drag.fileCount == 3)
        for _ in 0..<50 { await Task.yield() }
        #expect(try fixture.written.isEmpty && !browser.isExporting)

        drag.answer(true)
        for result in received { #expect(await result.value) }
        #expect(try fixture.written == ["a.pdf", "b.txt", "c.jpg"])
        #expect(try Data(contentsOf: fixture.directory.appending(path: "c.jpg")) == Data(repeating: 7, count: 3))
        #expect(browser.exportQuestion == nil && browser.problem == nil && !browser.isExporting)
        // They stay in the vault, and a promise is good for one copy.
        #expect(try await fixture.service.children(of: nil).count == 4)
        #expect(await !fixture.receive(fixture.files[0], of: drag).value)
        #expect(browser.exportQuestion == nil)
    }

    @Test func cancelWritesNothing() async throws {
        let fixture = try await Fixture()
        let drag = try #require(fixture.browser.startDrag(of: fixture.files))
        let first = fixture.receive(fixture.files[0], of: drag)
        try await fixture.waitForQuestion()
        drag.answer(false)
        #expect(await !first.value)
        // Asked for after the answer.
        #expect(await !fixture.receive(fixture.files[1], of: drag).value)
        #expect(try fixture.written.isEmpty)
        #expect(fixture.browser.exportQuestion == nil && fixture.browser.problem == nil)
    }

    @Test func questionsOfTwoDragsFollowEachOther() async throws {
        let fixture = try await Fixture()
        let browser = fixture.browser
        let first = try #require(browser.startDrag(of: [fixture.files[0]]))
        let second = try #require(browser.startDrag(of: [fixture.files[1]]))
        let received = [fixture.receive(fixture.files[0], of: first)]
        try await fixture.waitForQuestion()
        let later = fixture.receive(fixture.files[1], of: second)
        try await fixture.wait(for: "the second question to queue") { !browser.waitingQuestions.isEmpty }
        #expect(browser.exportQuestion === first)
        first.answer(false)
        try await fixture.wait(for: "the second question") { browser.exportQuestion === second }
        second.answer(true)
        #expect(await !received[0].value)
        #expect(await later.value)
        #expect(try fixture.written == ["b.txt"])
    }

    @Test func lockDuringQuestionWritesNothing() async throws {
        let fixture = try await Fixture()
        let drag = try #require(fixture.browser.startDrag(of: fixture.files))
        let received = fixture.receive(fixture.files[0], of: drag)
        try await fixture.waitForQuestion()
        fixture.browser.lock()
        drag.answer(true)
        #expect(await !received.value)
        #expect(fixture.browser.exportQuestion == nil)
        // Promises already given out say no name and write nothing.
        #expect(drag.name(of: fixture.files[1].id) == "SealedSeal")
        #expect(await !fixture.receive(fixture.files[2], of: drag).value)
        #expect(try fixture.written.isEmpty)
    }

    @Test func lockDuringWritingRemovesUnfinishedFile() async throws {
        let fixture = try await Fixture()
        let browser = fixture.browser
        await fixture.hooked.setDuringExport { _, target, _ in
            try Data("part".utf8).write(to: target)
            await MainActor.run { browser.lock() }
            throw VaultError.locked
        }
        let drag = try #require(browser.startDrag(of: fixture.files))
        let received = fixture.files.map { fixture.receive($0, of: drag) }
        try await fixture.waitForQuestion()
        drag.answer(true)
        for result in received { #expect(await !result.value) }
        #expect(try fixture.written.isEmpty)
        #expect(browser.isLocked && !browser.isExporting)
    }

    @Test func existingFileIsNotOverwritten() async throws {
        let fixture = try await Fixture()
        let existing = fixture.directory.appending(path: "a.pdf")
        try Data("mine".utf8).write(to: existing)
        let drag = try #require(fixture.browser.startDrag(of: [fixture.files[0]]))
        let received = fixture.receive(fixture.files[0], of: drag)
        try await fixture.waitForQuestion()
        drag.answer(true)
        #expect(await !received.value)
        #expect(try Data(contentsOf: existing) == Data("mine".utf8))
        #expect(fixture.browser.problem == .vault(.exportFailed))
    }

    @Test func failureLeavesNothingAndDoesNotStopOthers() async throws {
        let fixture = try await Fixture()
        await fixture.hooked.setDuringExport { _, target, _ in
            guard target.lastPathComponent == "a.pdf" else { return }
            try Data("part".utf8).write(to: target)
            throw VaultError.notAvailableOffline
        }
        let drag = try #require(fixture.browser.startDrag(of: fixture.files))
        let received = fixture.files.map { fixture.receive($0, of: drag) }
        try await fixture.waitForQuestion()
        drag.answer(true)
        var results: [Bool] = []
        for result in received { results.append(await result.value) }
        #expect(results == [false, true, true])
        #expect(try fixture.written == ["b.txt", "c.jpg"])
        #expect(fixture.browser.problem == .vault(.notAvailableOffline))
    }

    @Test func anotherFolderOpenedMeanwhileDoesNotStopExport() async throws {
        let fixture = try await Fixture()
        let drag = try #require(fixture.browser.startDrag(of: [fixture.files[0], fixture.files[1]]))
        await fixture.browser.go(to: .folder(fixture.photos.id))
        let received = fixture.receive(fixture.files[0], of: drag)
        try await fixture.waitForQuestion()
        drag.answer(true)
        #expect(await received.value)
        #expect(try fixture.written == ["a.pdf"])
        // The name does not outlive a lock, not even of an allowed drag.
        fixture.browser.lock()
        #expect(drag.name(of: fixture.files[1].id) == "SealedSeal")
    }

    // MARK: Move

    @Test func ownItemsDroppedBackAreMoved() async throws {
        let fixture = try await Fixture()
        let browser = fixture.browser
        let drag = try #require(browser.startDrag(of: fixture.files))
        // Even if the system offered the promised files as files.
        let provider = NSItemProvider(object: fixture.directory as NSURL)
        #expect(browser.takeDrop([provider], into: fixture.photos.id))
        try await fixture.wait(for: "the move") { browser.items.count == 1 }
        #expect(try await fixture.service.children(of: fixture.photos.id).count == 3)
        #expect(browser.importProgress == nil && browser.importOutcome == nil && browser.problem == nil)
        #expect(await !fixture.receive(fixture.files[0], of: drag).value)
        #expect(try fixture.written.isEmpty && browser.exportQuestion == nil)
    }

    /// iPhone and iPad have no `ItemsDrag`, only the identifiers in the dragged data.
    @Test func itemsDraggedByTouchAreMoved() async throws {
        let fixture = try await Fixture()
        let browser = fixture.browser
        let ids = fixture.files.prefix(2).map(\.id)
        #expect(browser.takeDrop([VaultItemsDrag.provider(for: ids)], into: fixture.photos.id, isTouch: true))
        try await fixture.wait(for: "the move") { !browser.items.contains { ids.contains($0.id) } }
        #expect(try await Set(fixture.service.children(of: fixture.photos.id).map(\.id)) == Set(ids))
    }

    @Test func fileFromOutsideIsImportedAfterDrag() async throws {
        let fixture = try await Fixture()
        let browser = fixture.browser
        let drag = try #require(browser.startDrag(of: fixture.files))
        drag.end(with: [])
        let source = fixture.directory.appending(path: "new.txt")
        try Data("made up".utf8).write(to: source)
        #expect(browser.takeDrop([NSItemProvider(object: source as NSURL)], into: fixture.photos.id))
        try await fixture.wait(for: "the import") { browser.importOutcome != nil }
        #expect(try await fixture.service.children(of: fixture.photos.id).map(\.name) == ["new.txt"])
    }

    @Test func folderAndTrashStayInWindow() async throws {
        let fixture = try await Fixture()
        let drag = try #require(fixture.browser.startDrag(of: [fixture.photos, fixture.files[0]]))
        #expect(drag.promised.isEmpty)
        let items = drag.draggingItems(at: .zero, scale: 1)
        #expect(items.count == 1 && items.allSatisfy { !($0.item is NSFilePromiseProvider) })
        #expect(await !fixture.receive(fixture.files[0], of: drag).value)
        #expect(ItemsDrag.operations(for: .outsideApplication) == .copy)

        await fixture.browser.moveToTrash([fixture.files[0].id])
        await fixture.browser.go(to: .trash)
        #expect(fixture.browser.startDrag(of: fixture.browser.items) == nil)
        // The folders in the sidebar are not in the trash.
        #expect(fixture.browser.startDrag(of: [fixture.photos]) != nil)
    }

    @Test func pasteboardHasNoNamesOrIdentifiers() async throws {
        let fixture = try await Fixture()
        let drag = try #require(fixture.browser.startDrag(of: fixture.files))
        let writers = drag.draggingItems(at: .zero, scale: 1).compactMap { $0.item as? any NSPasteboardWriting }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(pasteboard.writeObjects(writers))
        // The system offers a type with the name, and a promised one is not on the pasteboard before somebody reads it.
        let named = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-suggested-file-name")
        for writer in writers {
            #expect(writer.writingOptions?(forType: named, pasteboard: pasteboard) == .promised)
        }
        let items = try #require(pasteboard.pasteboardItems)
        #expect(items.count == 3 && pasteboard.types?.contains(.fileURL) == false)
        for (item, entry) in zip(items, fixture.files) {
            #expect(item.types.contains(.vaultItems))
            for type in item.types where type != named {
                let data = item.data(forType: type) ?? Data()
                #expect(data.range(of: Data(entry.name.utf8)) == nil, "\(type)")
                #expect(data.range(of: entry.id.bytes) == nil, "\(type)")
                #expect(data.range(of: entry.id.bytes.base64EncodedData()) == nil, "\(type)")
            }
        }
    }

    // MARK: Mouse

    /// Starts no real drag, which would follow the mouse of whoever works on this Mac.
    private final class RecordingMouseView: ItemMouseView {
        var frames: [CGRect] = []
        override func begin(_ drag: ItemsDrag, with items: [NSDraggingItem], from press: NSEvent) {
            frames = items.map(\.draggingFrame)
        }
    }

    private func event(
        _ type: NSEvent.EventType, _ point: CGPoint, in window: NSWindow? = nil, clicks: Int = 1,
        flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: flags, timestamp: 0,
                windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    @Test(arguments: [3, 600, 1197]) func pictureIsNextToPointer(start: CGFloat) async throws {
        let fixture = try await Fixture()
        let view = RecordingMouseView(frame: CGRect(x: 0, y: 0, width: 1200, height: 45))
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        var clicks = 0
        view.onClick = { _ in clicks += 1 }
        view.onDrag = { fixture.browser.startDrag(of: fixture.files) }
        let press = try event(.leftMouseDown, CGPoint(x: start, y: 20))
        let moves = try [2, 5].map { try event(.leftMouseDragged, CGPoint(x: start + $0, y: 20)) }
        press.send(to: view, followedBy: [moves[0], try event(.leftMouseUp, CGPoint(x: start + 2, y: 20))])
        #expect(view.frames.isEmpty && clicks == 1)
        press.send(to: view, followedBy: moves)
        #expect(view.frames.count == 3 && clicks == 1)
        for frame in view.frames {
            // The view is flipped, so the pointer is 25 points below its top.
            #expect(frame.origin == CGPoint(x: start + 10, y: 35))
            #expect((10...100).contains(frame.width) && (10...100).contains(frame.height))
        }
    }

    /// The items as the window makes them. That nothing else gets the same click can only be checked in the app.
    @Test func clicksInWindowSelectAndOpen() async throws {
        let fixture = try await Fixture()
        let browser = fixture.browser
        let size = CGSize(width: 1000, height: 600)
        let host = NSHostingView(
            rootView: MainWindowView(model: browser, layout: .constant(.list)).frame(
                width: size.width, height: size.height))
        // Never shown.
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        var rows: [ItemMouseView] = []
        try await fixture.wait(for: "four rows") {
            host.layoutSubtreeIfNeeded()
            rows = Self.mouseViews(in: host).filter { $0.bounds.width > 400 }
            return rows.count == 4
        }
        rows.sort { $0.convert(CGPoint.zero, to: nil).y > $1.convert(CGPoint.zero, to: nil).y }
        let points = rows.map { $0.convert(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil) }

        try click(points[1], in: window)
        #expect(browser.selection == [browser.items[1].id])
        // A menu belongs to SwiftUI.
        #expect(itemView(for: try event(.rightMouseDown, points[1], in: window), in: window) == nil)
        #expect(itemView(for: try event(.leftMouseDown, points[1], in: window, flags: .control), in: window) == nil)

        // While selecting, each click adds or removes the item and a double click opens nothing.
        browser.startSelecting()
        try click(points[2], in: window)
        #expect(browser.selection == [browser.items[1].id, browser.items[2].id])
        try click(points[1], in: window)
        try click(points[0], in: window)
        try click(points[0], in: window, count: 2)
        #expect(browser.selection == [browser.items[2].id] && browser.isSelecting && fixture.opened.isEmpty)
        // The Edit menu sends Command-A to what has the focus, which is the list after a click.
        try await fixture.wait(for: "the focus") {
            host.layoutSubtreeIfNeeded()
            _ = window.firstResponder?.tryToPerform(#selector(NSResponder.selectAll(_:)), with: nil)
            return browser.selection.count == browser.items.count
        }
        browser.endSelecting()

        for id in [fixture.files[0].id, fixture.photos.id] {
            let index = try #require(browser.items.firstIndex { $0.id == id })
            try click(points[index], in: window)
            #expect(browser.selection == [id])
            try click(points[index], in: window, count: 2)
        }
        try await fixture.wait(for: "the open folder") { browser.location == .folder(fixture.photos.id) }
        #expect(fixture.opened == ["a.pdf"])
    }

    private func click(_ point: CGPoint, in window: NSWindow, count: Int = 1) throws {
        let press = try event(.leftMouseDown, point, in: window, clicks: count)
        let view = try #require(itemView(for: press, in: window))
        press.send(to: view, followedBy: [try event(.leftMouseUp, point, in: window, clicks: count)])
    }

    /// The item that gets the event, `nil` when it belongs to SwiftUI.
    private func itemView(for event: NSEvent, in window: NSWindow) -> ItemMouseView? {
        let original = ItemMouseView.currentEvent
        defer { ItemMouseView.currentEvent = original }
        ItemMouseView.currentEvent = { event }
        return window.contentView?.hitTest(event.locationInWindow) as? ItemMouseView
    }

    private static func mouseViews(in view: NSView) -> [ItemMouseView] {
        view.subviews.flatMap { ($0 as? ItemMouseView).map { [$0] } ?? mouseViews(in: $0) }
    }
}

extension NSEvent {
    /// The view then follows the mouse by the other events.
    @MainActor fileprivate func send(to view: ItemMouseView, followedBy events: [NSEvent]) {
        let original = ItemMouseView.nextEvent
        defer { ItemMouseView.nextEvent = original }
        var rest = events[...]
        ItemMouseView.nextEvent = { _ in rest.popFirst() }
        view.mouseDown(with: self)
    }
}
#endif
