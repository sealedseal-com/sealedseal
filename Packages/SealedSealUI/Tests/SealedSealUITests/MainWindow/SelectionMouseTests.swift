#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The mouse over several selected items on the Mac, in a window that is never shown. However they were selected, all of
/// them get the same.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct SelectionMouseTests {
    enum Way: CaseIterable { case command, shift, marks }
    enum Place: CaseIterable { case folder, results, trash }
    typealias ItemLayout = MainWindowView.ItemLayout

    nonisolated static let layouts: [ItemLayout] = [.list, .grid]

    @MainActor private final class Prompts { var all: [Prompt] = [] }

    /// The folder "Work" has the folders "file 1", with a picture, and "file 2", and then four files.
    @MainActor private final class Fixture {
        let service = InMemoryVaultService()
        let browser: VaultBrowser
        let work: FileID
        let prompts = Prompts()
        let window: NSWindow
        private let isWholeWindow: Bool

        /// The window is there before what is shown in it, as in the app.
        init(_ layout: ItemLayout, _ place: Place = .folder, isWholeWindow: Bool = false) async throws {
            self.isWholeWindow = isWholeWindow
            _ = try await service.createVault(password: "made-up password")
            await service.setSynchronized(true)
            work = try await service.createFolder(named: "Work", in: nil).id
            _ = try await service.createFolder(named: "Archive", in: nil)
            let pictured = try await service.createFolder(named: "file 1", in: work).id
            await service.setThumbnail(try ThumbnailTests.thumbnail(), of: pictured)
            _ = try await service.createFolder(named: "file 2", in: work)
            for name in ["file 3.pdf", "file 4.txt", "file 5.jpg", "file 6.zip"] {
                _ = try await service.addFile(named: name, content: Data("made up".utf8), into: work)
            }
            browser = VaultBrowser(service: service, defaults: MemoryDefaults(), onLocked: {})
            await browser.reload()
            let size = CGSize(width: 1000, height: 700)
            window = NSWindow(
                contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let prompts = prompts
            let view =
                isWholeWindow
                ? AnyView(MainWindowView(model: browser, layout: .constant(layout)))
                : AnyView(ItemsView(model: browser, layout: layout) { prompts.all.append($0) })
            window.contentView = NSHostingView(
                rootView: view.environment(\.locale, Locale(identifier: "en"))
                    .frame(width: size.width, height: size.height))
            try await settle()
            await browser.go(to: .folder(work))
            if place == .trash {
                await browser.moveToTrash(browser.items.map(\.id))
                await browser.go(to: .trash)
            } else if place == .results {
                browser.search(for: "file")
                await browser.indexing?.value
            }
            try await wait(for: "the items") { self.browser.items.count == 6 && self.places.count == 6 }
            try await settle()
        }

        deinit { MainActor.assumeIsolated { window.close() } }

        var host: NSView { window.contentView ?? NSView() }

        /// In the order of the items.
        var views: [ItemMouseView] {
            host.layoutSubtreeIfNeeded()
            let edge = isWholeWindow ? Theme.Metrics.sidebarWidth : 0
            return Self.mouseViews(in: host).filter { frame(of: $0).minX > edge }.sorted { one, other in
                let (first, second) = (frame(of: one), frame(of: other))
                return abs(first.midY - second.midY) > 5 ? first.midY > second.midY : first.midX < second.midX
            }
        }

        var sidebar: [ItemMouseView] {
            Self.mouseViews(in: host).filter { frame(of: $0).maxX <= Theme.Metrics.sidebarWidth }
                .sorted { frame(of: $0).midY > frame(of: $1).midY }
        }

        var places: [CGPoint] { views.map { middle(of: $0) } }

        func middle(of view: NSView) -> CGPoint { CGPoint(x: frame(of: view).midX, y: frame(of: view).midY) }

        func frame(of view: NSView) -> CGRect { view.convert(view.bounds, to: nil) }

        private static func mouseViews(in view: NSView) -> [ItemMouseView] {
            view.subviews.flatMap { ($0 as? ItemMouseView).map { [$0] } ?? mouseViews(in: $0) }
        }

        func wait(
            for what: Comment, at location: SourceLocation = #_sourceLocation, until condition: () async throws -> Bool
        ) async throws {
            let end = ContinuousClock.now + .seconds(10)
            while try await !condition() {
                try #require(ContinuousClock.now < end, "Waited too long for \(what)", sourceLocation: location)
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        /// Lets SwiftUI draw the last change; nothing tells when it has.
        func settle() async throws {
            for _ in 0..<8 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        // MARK: Mouse

        private func event(
            _ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = []
        ) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        /// The way of an event through the window, with the view of an item as the app has it.
        private func send(_ event: NSEvent, followedBy next: NSEvent? = nil) {
            let (current, following) = (ItemMouseView.currentEvent, ItemMouseView.nextEvent)
            defer { (ItemMouseView.currentEvent, ItemMouseView.nextEvent) = (current, following) }
            ItemMouseView.currentEvent = { event }
            var rest = next
            ItemMouseView.nextEvent = { _ in
                defer { rest = nil }
                return rest
            }
            if next != nil, let item = host.hitTest(event.locationInWindow) as? ItemMouseView {
                item.mouseDown(with: event)
            } else {
                window.sendEvent(event)
            }
        }

        func click(_ index: Int, _ flags: NSEvent.ModifierFlags = []) throws {
            let place = places[index]
            send(try event(.leftMouseDown, place, flags), followedBy: try event(.leftMouseUp, place, flags))
        }

        /// The third, fourth and fifth item.
        func select(by way: Way) async throws {
            switch way {
            case .command:
                try click(4)
                for index in [3, 2] { try click(index, .command) }
            case .shift:
                try click(2)
                try click(4, .shift)
            case .marks:
                browser.startSelecting()
                try await settle()
                for index in 2...4 { try click(index) }
            }
            #expect(browser.selection == Set(browser.items[2...4].map(\.id)))
            #expect(browser.isSelecting == (way == .marks))
            await browser.loadSelectedStatuses()
            try await settle()
        }

        /// The open menu, which SwiftUI keeps up to date, after the button was released. No menu is shown.
        func menu(at point: CGPoint, control: Bool = false) async throws -> NSMenu {
            let press = try event(control ? .leftMouseDown : .rightMouseDown, point, control ? .control : [])
            send(press)
            let menu = try #require(host.menu(for: press))
            menu.delegate?.menuWillOpen?(menu)
            send(try event(control ? .leftMouseUp : .rightMouseUp, point, control ? .control : []))
            try await settle()
            return menu
        }

        func choose(_ title: String, in menu: NSMenu, at location: SourceLocation = #_sourceLocation) throws {
            let index = try #require(
                menu.items.firstIndex { $0.title == title }, "\(menu.items.map(\.title))", sourceLocation: location)
            menu.performActionForItem(at: index)
            menu.delegate?.menuDidClose?(menu)
        }

        // MARK: Drags

        /// Drags what the item would give to the mouse. Returns what was dragged.
        func drag(_ index: Int, to point: CGPoint) async throws -> [FileID] {
            let drag = try #require(views[index].onDrag())
            let drop = Drop(at: point, in: window)
            defer { drop.draggingPasteboard.releaseGlobally() }
            try #require(drop.enter())
            try await settle()
            #expect(try isHighlighted(around: point))
            #expect(drop.perform() && drag.takeForMove() == nil)
            try await settle()
            #expect(try !isHighlighted(around: point))
            return drag.ids
        }

        /// Whether the edge of the item there has the color of a target. That of the whole window does not count.
        private func isHighlighted(around point: CGPoint) throws -> Bool {
            let view = try #require((views + sidebar).first { frame(of: $0).contains(point) })
            let pixels = try Pixels(pointsOf: host)
            let edge = frame(of: view)
            let accent = Pixels.RGB(red: 0.498, green: 0.89, blue: 0.847)
            let row = pixels.height - Int(edge.midY)
            return (Int(edge.minX)...Int(edge.minX) + 2).contains { pixels[$0, row].distance(to: accent) < 0.15 }
        }

        func content(of folder: FileID?) async throws -> Set<FileID> {
            try await Set(service.children(of: folder).map(\.id))
        }
    }

    // MARK: Menu

    /// The release of the right button must not clear the selection under the open menu.
    @Test(arguments: layouts, Way.allCases) func menuIsForWholeSelection(layout: ItemLayout, way: Way) async throws {
        for place in [Place.folder, .results] {
            let fixture = try await Fixture(layout, place)
            let (browser, service) = (fixture.browser, fixture.service)
            try await fixture.select(by: way)
            let selected = browser.selection
            let point = fixture.places[3]

            let titles = try await fixture.menu(at: point).items.map(\.title)
            #expect(browser.selection == selected)
            for single in ["file 4.txt", "Open", "Rename…", "Export…", "Show in Folder", "Choose Picture…"] {
                #expect(!titles.contains(single))
            }

            try fixture.choose("Move to…", in: try await fixture.menu(at: point))
            guard case .move(let moved)? = fixture.prompts.all.last else { throw CocoaError(.featureUnsupported) }
            #expect(Set(moved) == selected)

            try fixture.choose("Remove from This Device", in: try await fixture.menu(at: point))
            try await fixture.wait(for: "the removal") {
                for id in selected where try await service.status(of: id).state != .inCloudOnly { return false }
                return true
            }
            try fixture.choose("Always Offline", in: try await fixture.menu(at: point))
            try await fixture.wait(for: "the mode") {
                for id in selected where try await service.status(of: id).mode != .alwaysOffline { return false }
                return true
            }
            #expect(browser.selection == selected)
            try fixture.choose("Move to Trash", in: try await fixture.menu(at: point))
            try await fixture.wait(for: "the trash") { try await Set(service.trash().map(\.id)) == selected }
        }
    }

    @Test(arguments: layouts, Way.allCases) func menuInTrashIsForWholeSelection(
        layout: ItemLayout, way: Way
    ) async throws {
        let fixture = try await Fixture(layout, .trash)
        try await fixture.select(by: way)
        let selected = fixture.browser.selection
        let point = fixture.places[2]
        try fixture.choose("Delete Permanently…", in: try await fixture.menu(at: point))
        guard case .deletePermanently(let ids)? = fixture.prompts.all.last else {
            throw CocoaError(.featureUnsupported)
        }
        #expect(Set(ids) == selected)
        try fixture.choose("Restore", in: try await fixture.menu(at: point))
        try await fixture.wait(for: "the return") { try await fixture.content(of: fixture.work) == selected }
    }

    /// It says which item it is for, and the selection stays.
    @Test(arguments: layouts, [Way.command, .marks]) func menuOfAnotherItemIsOnlyForIt(
        layout: ItemLayout, way: Way
    ) async throws {
        let fixture = try await Fixture(layout)
        try await fixture.select(by: way)
        let (selected, other) = (fixture.browser.selection, fixture.browser.items[5])
        for control in [false, true] {
            let titles = try await fixture.menu(at: fixture.places[5], control: control).items.map(\.title)
            #expect(titles.contains(other.name) && titles.contains("Rename…"))
            #expect(fixture.browser.selection == selected)
        }
        let menu = try await fixture.menu(at: fixture.places[5])
        try fixture.choose("Move to Trash", in: menu)
        try await fixture.wait(for: "the trash") { try await fixture.service.trash().map(\.id) == [other.id] }
        #expect(fixture.browser.selection == selected)
    }

    @Test(arguments: layouts) func controlClickOpensMenuOfSelection(layout: ItemLayout) async throws {
        let fixture = try await Fixture(layout)
        try await fixture.select(by: .command)
        let selected = fixture.browser.selection
        let menu = try await fixture.menu(at: fixture.places[2], control: true)
        #expect(fixture.browser.selection == selected)
        #expect(!menu.items.map(\.title).contains("Rename…"))
        try fixture.choose("Move to Trash", in: menu)
        try await fixture.wait(for: "the trash") { try await fixture.service.trash().count == 3 }
    }

    @Test func plainClickReplacesSelection() async throws {
        let fixture = try await Fixture(.grid)
        try await fixture.select(by: .command)
        try fixture.click(3, .command)
        #expect(fixture.browser.selection.count == 2)
        try fixture.click(3)
        #expect(fixture.browser.selection == [fixture.browser.items[3].id] && !fixture.browser.isSelecting)
    }

    // MARK: Drops

    /// Another folder was open before, and SwiftUI then puts the target of the whole window over those of the folders.
    @Test(arguments: layouts, [Place.folder, .results]) func selectionIsDroppedOnFolders(
        layout: ItemLayout, place: Place
    ) async throws {
        for way in Way.allCases {
            // With a picture and without one.
            for target in [0, 1] {
                let fixture = try await Fixture(layout, place, isWholeWindow: true)
                try await fixture.select(by: way)
                let (selected, folder) = (fixture.browser.selection, fixture.browser.items[target].id)
                #expect(Set(try await fixture.drag(3, to: fixture.places[target])) == selected)
                try await fixture.wait(for: "the move") { try await fixture.content(of: folder) == selected }
            }
        }
    }

    @Test(arguments: layouts) func oneItemIsDroppedOnFolder(layout: ItemLayout) async throws {
        let fixture = try await Fixture(layout, isWholeWindow: true)
        // Not one of the selected ones.
        try await fixture.select(by: .command)
        let (folder, file) = (fixture.browser.items[1].id, fixture.browser.items[5].id)
        #expect(try await fixture.drag(5, to: fixture.places[1]) == [file])
        try await fixture.wait(for: "the move") { try await fixture.content(of: folder) == [file] }
    }

    @Test(arguments: layouts) func selectionIsDroppedOnSidebar(layout: ItemLayout) async throws {
        let fixture = try await Fixture(layout, isWholeWindow: true)
        try await fixture.select(by: .command)
        let selected = fixture.browser.selection
        let archive = try #require(fixture.browser.sidebarFolders.first).id
        let row = try #require(fixture.sidebar.first)
        #expect(Set(try await fixture.drag(2, to: fixture.middle(of: row))) == selected)
        try await fixture.wait(for: "the move") { try await fixture.content(of: archive) == selected }
    }

    /// On a file, and where no item is.
    @Test(arguments: layouts) func dropBesideFoldersMovesNothing(layout: ItemLayout) async throws {
        let fixture = try await Fixture(layout, isWholeWindow: true)
        let before = try await fixture.content(of: fixture.work)
        for point in [fixture.places[4], CGPoint(x: 600, y: 60)] {
            _ = try #require(fixture.views[3].onDrag())
            let drop = Drop(at: point, in: fixture.window)
            defer { drop.draggingPasteboard.releaseGlobally() }
            #expect(drop.enter() && fixture.browser.folderUnderDrop == nil)
            #expect(drop.perform())
            try await fixture.settle()
            #expect(try await fixture.content(of: fixture.work) == before)
        }
    }

    @Test(arguments: layouts) func folderDroppedOnItselfStays(layout: ItemLayout) async throws {
        let fixture = try await Fixture(layout, isWholeWindow: true)
        try fixture.click(1)
        try fixture.click(3, .command)
        let before = try await fixture.content(of: fixture.work)
        let drag = try #require(fixture.views[1].onDrag())
        let drop = Drop(at: fixture.places[1], in: fixture.window)
        defer { drop.draggingPasteboard.releaseGlobally() }
        #expect(drop.enter() && fixture.browser.folderUnderDrop == nil)
        _ = drop.perform()
        #expect(drag.takeForMove() == nil)
        try await fixture.settle()
        #expect(try await fixture.content(of: fixture.work) == before && fixture.browser.problem == nil)
    }

    // MARK: Everything else for the selection

    @Test(arguments: layouts, Way.allCases) func rowCountAndKeyboardUseWholeSelection(
        layout: ItemLayout, way: Way
    ) async throws {
        let fixture = try await Fixture(layout)
        let browser = fixture.browser
        try await fixture.select(by: way)
        let selected = browser.selection
        let bar = ActionBar(rowFor: browser)
        for item in [ActionBar.Item.move, .keep, .moveToTrash] {
            #expect(bar.items.contains(item) && bar.isEnabled(item))
        }
        #expect(bar.more.itemActions.isDisjoint(with: [.rename, .export, .choosePicture]))
        #expect(String(localized: browser.countTitle(isTouch: false)).contains("3"))

        let key = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: fixture.window.windowNumber, context: nil, characters: "\u{7F}",
                charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51))
        // As the app does with a key and Command.
        if !fixture.window.performKeyEquivalent(with: key) { fixture.window.sendEvent(key) }
        try await fixture.wait(for: "the trash") {
            try await Set(fixture.service.trash().map(\.id)) == selected
        }
    }
}
#endif
