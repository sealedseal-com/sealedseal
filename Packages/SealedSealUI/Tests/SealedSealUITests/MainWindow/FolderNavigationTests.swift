#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The sidebar with the top-level folders and the path in the header of the Mac, never in a shown window.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) final class FolderNavigationTests {
    private struct Fixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        /// Each folder lies in the previous one.
        let chain: [FileID]
        let photos: FileID
    }

    private static let short = ["Documents", "Contracts", "2025"]
    private static let long =
        ["Documents", "Contracts and agreements", "Flat in Brno", "Lease from 2025", "Appendices", "Signed", "Scans"]

    private func makeFixture(_ names: [String] = short) async throws -> Fixture {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        var chain: [FileID] = []
        for name in names { chain.append(try await service.createFolder(named: name, in: chain.last).id) }
        let photos = try await service.createFolder(named: "Photos", in: nil).id
        let browser = VaultBrowser(service: service, onLocked: {})
        await browser.reload()
        return Fixture(service: service, browser: browser, chain: chain, photos: photos)
    }

    private func wait(
        for what: Comment, at location: SourceLocation = #_sourceLocation, until condition: () -> Bool
    ) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(ContinuousClock.now < end, "Waited too long for \(what)", sourceLocation: location)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// SwiftUI makes the elements for VoiceOver only when something asks for them, as VoiceOver does.
    private static func setAccessibility(_ isOn: Bool) {
        NSApplication.shared.accessibilitySetValue(
            isOn, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
    }

    init() { Self.setAccessibility(true) }

    isolated deinit { Self.setAccessibility(false) }

    // MARK: Sidebar

    @Test func sidebarHasOnlyTopLevelFolders() async throws {
        let browser = try await makeFixture().browser
        #expect(browser.sidebarFolders(isTouch: false).map(\.entry.name) == ["Documents", "Photos"])
        #expect(browser.sidebarFolders(isTouch: true) == browser.folders && browser.folders.count == 4)
    }

    @Test func topLevelFolderOfOpenOneIsHighlighted() async throws {
        let fixture = try await makeFixture()
        let (browser, chain) = (fixture.browser, fixture.chain)
        func highlighted() -> FileID? { browser.highlightedFolder(isTouch: false) }
        #expect(highlighted() == nil)
        for id in chain {
            await browser.go(to: .folder(id))
            #expect(highlighted() == chain[0])
            #expect(browser.highlightedFolder(isTouch: true) == id)
        }
        browser.search(for: "photos")
        await browser.indexing?.value
        #expect(browser.isShowingResults && highlighted() == nil)
        await browser.go(to: .folder(fixture.photos))
        #expect(highlighted() == fixture.photos)
        await browser.go(to: .trash)
        #expect(highlighted() == nil)
    }

    @Test func highlightFollowsMovedOpenFolder() async throws {
        let fixture = try await makeFixture()
        let (browser, documents) = (fixture.browser, fixture.chain[0])
        await browser.go(to: .folder(documents))
        await browser.move([documents], into: fixture.photos)
        #expect(browser.location == .folder(documents))
        #expect(browser.sidebarFolders(isTouch: false).map(\.id) == [fixture.photos])
        #expect(browser.highlightedFolder(isTouch: false) == fixture.photos)
        await browser.move([documents], into: nil)
        #expect(browser.sidebarFolders(isTouch: false).map(\.id) == [documents, fixture.photos])
        #expect(browser.highlightedFolder(isTouch: false) == documents)
    }

    @Test func voiceOverTellsOpenFolderFromOneAroundIt() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for (open, isSelected) in [(fixture.chain[0], true), (fixture.chain[2], false)] {
            await browser.go(to: .folder(open))
            let window = window(
                with: SidebarView(model: browser, onPrompt: { _ in }, onSettings: nil),
                size: CGSize(width: 232, height: 500))
            defer { window.close() }
            let row = try #require(Self.element("Documents", in: window))
            #expect(row.isSelected == isSelected)
            #expect((row.value as? String ?? "").isEmpty)
            #expect(Self.element("Contracts", in: window) == nil)
        }
    }

    // MARK: Path

    /// What the narrowest window leaves next to the sidebar.
    private static let narrowest = CGSize(width: 860 - Theme.Metrics.sidebarWidth - 1, height: 90)

    private func header(of browser: VaultBrowser, size: CGSize = narrowest) -> NSWindow {
        window(
            with: HeaderView(model: browser, layout: .constant(.list), onPrompt: { _ in }, onImport: { _ in }),
            size: size)
    }

    private func window(with view: some View, size: CGSize) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    @Test func everyFolderOfShortPathOpens() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for (index, name) in Self.short.dropLast().enumerated() {
            await browser.go(to: .folder(fixture.chain[2]))
            let window = header(of: browser, size: CGSize(width: 1000, height: 90))
            defer { window.close() }
            #expect(Self.element("Folders Above", in: window) == nil)
            #expect(try #require(Self.element(name, in: window)).press())
            try await wait(for: "the folder \(name)") { browser.location == .folder(fixture.chain[index]) }
        }
    }

    @Test func longPathKeepsParentInNarrowestWindow() async throws {
        for names in [Self.long, ["Documents", String(repeating: "Very long name, ", count: 12) + "end", "Open"]] {
            let fixture = try await makeFixture(names)
            let browser = fixture.browser
            await browser.go(to: .folder(try #require(fixture.chain.last)))
            let window = header(of: browser)
            defer { window.close() }
            let parent = try #require(Self.element(names[names.count - 2], in: window))
            let menu = try #require(Self.element("Folders Above", in: window))
            let (menuFrame, parentFrame) = (try #require(menu.frame), try #require(parent.frame))
            #expect(menuFrame.maxX <= parentFrame.minX + 6)
            #expect(parentFrame.width > 30)
            #expect(Self.element("Documents", in: window) == nil)
            #expect(parent.press())
            try await wait(for: "the parent") { browser.location == .folder(fixture.chain[names.count - 2]) }
        }
    }

    @Test func foldersOfPathTakeDrops() async throws {
        for (names, size) in [(Self.short, CGSize(width: 1000, height: 90)), (Self.long, Self.narrowest)] {
            let fixture = try await makeFixture(names)
            let browser = fixture.browser
            let open = try #require(fixture.chain.last)
            await browser.go(to: .folder(open))
            let shown = header(of: browser, size: size)
            defer { shown.close() }
            let targets = zip(names, fixture.chain).dropLast().filter { Self.element($0.0, in: shown) != nil }
            #expect(!targets.isEmpty)
            for (name, folder) in targets {
                let file = try await fixture.service.addFile(
                    named: "\(name).txt", content: Data("made up".utf8), into: open)
                await browser.reload()
                let drag = try #require(browser.startDrag(of: [file]))
                let window = header(of: browser, size: size)
                defer { window.close() }
                let place = try #require(Self.element(name, in: window)?.frame)
                let info = Drop(at: window.convertPoint(fromScreen: CGPoint(x: place.midX, y: place.midY)), in: window)
                defer { info.draggingPasteboard.releaseGlobally() }
                try #require(info.perform())
                #expect(drag.takeForMove() == nil)
                try await wait(for: "the move to \(name)") { !browser.items.contains { $0.id == file.id } }
                #expect(try await fixture.service.children(of: folder).contains { $0.id == file.id })
            }
        }
    }

    /// What is not in the path is in the menu. The menu itself would open a window, so only its content is tested.
    @Test func foldersLeftOutOpenFromMenu() async throws {
        let fixture = try await makeFixture(Self.long)
        let browser = fixture.browser
        let open = try #require(fixture.chain.last)
        await browser.go(to: .folder(open))
        let path = browser.currentPath
        #expect(path.map(\.id) == fixture.chain.dropLast())
        for folder in path {
            await browser.go(to: .folder(open))
            let window = window(
                with: VStack { FolderPathMenu(model: browser, folders: path) }, size: CGSize(width: 300, height: 400))
            defer { window.close() }
            #expect(try #require(Self.element(folder.entry.name, in: window)).press())
            try await wait(for: "the folder from the menu") { browser.location == .folder(folder.id) }
        }
    }

    // MARK: Pictures

    /// See `OffscreenRenderer`.
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func images() async throws {
        for (name, names) in [("short", Self.short), ("long", Self.long)] {
            let fixture = try await makeFixture(names)
            await fixture.browser.go(to: .folder(try #require(fixture.chain.last)))
            for width in [860, 1280] {
                try await OffscreenRenderer.render(
                    MainWindowView(model: fixture.browser, layout: .constant(.list)),
                    named: "path-\(name)-\(width)", size: CGSize(width: width, height: 500))
            }
        }
    }

    // MARK: Accessibility and drops

    /// The element with the label, as VoiceOver finds it.
    private static func element(_ label: String, in window: NSWindow) -> Element? {
        func find(in object: Any) -> Element? {
            guard let element = Element(object) else { return nil }
            if element.names.contains(label) { return element }
            for child in element.children {
                if let found = find(in: child) { return found }
            }
            return nil
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return window.contentView.flatMap(find)
    }
}

/// One element of the accessibility tree. Those of SwiftUI have methods of `NSAccessibilityProtocol` without declaring
/// it, and which ones depends on the element and the system. Calling a missing one would end the whole test process, so
/// each is asked for first.
@MainActor private struct Element {
    private let object: NSObject

    init?(_ object: Any) {
        guard let object = object as? NSObject else { return nil }
        self.object = object
    }

    private func ask<Value>(_ selector: Selector, _ value: (any NSAccessibilityProtocol) -> Value) -> Value? {
        guard object.responds(to: selector) else { return nil }
        return value(unsafeBitCast(object, to: (any NSAccessibilityProtocol).self))
    }

    /// The label and the title, which a menu has instead. Either may be an attributed string, so they are not read as a
    /// `String`.
    var names: [String] {
        let getters = [
            #selector(NSAccessibilityProtocol.accessibilityLabel),
            #selector(NSAccessibilityProtocol.accessibilityTitle),
        ]
        return getters.compactMap { getter in
            guard object.responds(to: getter) else { return nil }
            let name = object.perform(getter)?.takeUnretainedValue()
            return (name as? NSAttributedString)?.string ?? name as? String
        }
    }

    var children: [Any] {
        ask(#selector(NSAccessibilityProtocol.accessibilityChildren)) { $0.accessibilityChildren() ?? [] } ?? []
    }

    var value: Any? {
        ask(#selector(NSAccessibilityProtocol.accessibilityValue)) { $0.accessibilityValue() } ?? nil
    }

    /// `nil` when the element does not tell, as also below.
    var isSelected: Bool? {
        ask(#selector(NSAccessibilityProtocol.isAccessibilitySelected)) { $0.isAccessibilitySelected() }
    }

    var frame: CGRect? {
        ask(Selector(("accessibilityFrame"))) { $0.accessibilityFrame() }
    }

    /// Returns whether the element took it.
    func press() -> Bool {
        ask(#selector(NSAccessibilityProtocol.accessibilityPerformPress)) { $0.accessibilityPerformPress() } ?? false
    }
}

/// A drag of items of the vault over a window, without the mouse.
@MainActor private final class Drop: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingLocation: CGPoint
    let draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation = [.copy, .move, .generic]
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    let draggedImage: NSImage? = nil
    var draggedImageLocation: CGPoint { draggingLocation }
    var draggingFormation = NSDraggingFormation.none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight = NSSpringLoadingHighlight.none

    init(at place: CGPoint, in window: NSWindow) {
        draggingLocation = place
        draggingDestinationWindow = window
        super.init()
        let item = NSPasteboardItem()
        item.setData(Data(), forType: .vaultItems)
        draggingPasteboard.writeObjects([item])
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}

    func perform() -> Bool {
        guard let content = draggingDestinationWindow?.contentView else { return false }
        let targets = Self.targets(in: content).filter {
            $0.bounds.contains($0.convert(draggingLocation, from: nil))
        }
        guard targets.count == 1, let target = targets.first, !target.draggingEntered(self).isEmpty else {
            return false
        }
        return target.prepareForDragOperation(self) && target.performDragOperation(self)
    }

    /// The views that take drops.
    private static func targets(in view: NSView) -> [NSView] {
        (view.registeredDraggedTypes.isEmpty ? [] : [view]) + view.subviews.flatMap(targets)
    }
}
#endif
