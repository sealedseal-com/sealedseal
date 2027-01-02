#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The sidebar with the top-level folders and the path in the header of a wide window on the Mac and on iPad, never in
/// a shown window.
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
        #expect(browser.sidebarFolders.map(\.entry.name) == ["Documents", "Photos"])
        #expect(browser.folders.count == 4)
    }

    @Test func topLevelFolderOfOpenOneIsHighlighted() async throws {
        let fixture = try await makeFixture()
        let (browser, chain) = (fixture.browser, fixture.chain)
        func highlighted() -> FileID? { browser.highlightedFolder }
        #expect(highlighted() == nil)
        for id in chain {
            await browser.go(to: .folder(id))
            #expect(highlighted() == chain[0])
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
        #expect(browser.sidebarFolders.map(\.id) == [fixture.photos])
        #expect(browser.highlightedFolder == fixture.photos)
        await browser.move([documents], into: nil)
        #expect(browser.sidebarFolders.map(\.id) == [documents, fixture.photos])
        #expect(browser.highlightedFolder == documents)
    }

    @Test(arguments: [false, true]) func voiceOverTellsOpenFolderFromOneAroundIt(isTouch: Bool) async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for (open, isSelected) in [(fixture.chain[0], true), (fixture.chain[2], false)] {
            await browser.go(to: .folder(open))
            let window = window(
                with: SidebarView(model: browser, onPrompt: { _ in }, onSettings: nil)
                    .environment(\.isTouch, isTouch),
                size: CGSize(width: 232, height: 500))
            defer { window.close() }
            let row = try #require(Self.element("Documents", in: window))
            #expect(row.isSelected == isSelected)
            #expect((row.value as? String ?? "").isEmpty)
            #expect(try #require(row.frame).height >= (isTouch ? 44 : 32))
            #expect(Self.element("Photos", in: window) != nil)
            #expect(Self.element("Contracts", in: window) == nil)
        }
    }

    // MARK: Path

    /// What the narrowest window leaves next to the sidebar.
    private static let narrowest = CGSize(width: 860 - Theme.Metrics.sidebarWidth - 1, height: 90)

    private func header(of browser: VaultBrowser, isTouch: Bool, size: CGSize = narrowest) -> NSWindow {
        window(
            with: HeaderView(model: browser, layout: .constant(.list), onPrompt: { _ in }, onImport: { _ in })
                .environment(\.isTouch, isTouch),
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

    @Test(arguments: [false, true]) func everyFolderOfShortPathOpens(isTouch: Bool) async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        for (index, name) in Self.short.dropLast().enumerated() {
            await browser.go(to: .folder(fixture.chain[2]))
            let window = header(of: browser, isTouch: isTouch, size: CGSize(width: 1000, height: 90))
            defer { window.close() }
            #expect(Self.element("Folders Above", in: window) == nil)
            #expect(try #require(Self.element(name, in: window)).press())
            try await wait(for: "the folder \(name)") { browser.location == .folder(fixture.chain[index]) }
        }
    }

    @Test(arguments: [false, true]) func longPathKeepsParentInNarrowestWindow(isTouch: Bool) async throws {
        for names in [Self.long, ["Documents", String(repeating: "Very long name, ", count: 12) + "end", "Open"]] {
            let fixture = try await makeFixture(names)
            let browser = fixture.browser
            await browser.go(to: .folder(try #require(fixture.chain.last)))
            let window = header(of: browser, isTouch: isTouch)
            defer { window.close() }
            let parent = try #require(Self.element(names[names.count - 2], in: window))
            let menu = try #require(Self.element("Folders Above", in: window))
            let (menuFrame, parentFrame) = (try #require(menu.frame), try #require(parent.frame))
            #expect(menuFrame.maxX <= parentFrame.minX)
            #expect(parentFrame.width > 30)
            #expect(Self.element("Documents", in: window) == nil)
            #expect(parent.press())
            try await wait(for: "the parent") { browser.location == .folder(fixture.chain[names.count - 2]) }
        }
    }

    /// On iPad at the edges of the targets, which are higher than the text. The drag is the one of the Mac also there: a
    /// pasteboard cannot stand for a drag on iPad, because macOS 26 gives no data of our type from it. What iPad drags is
    /// in `ItemsDragTests`.
    @Test(arguments: [false, true]) func foldersOfPathTakeDrops(isTouch: Bool) async throws {
        for (names, size) in [(Self.short, CGSize(width: 1000, height: 90)), (Self.long, Self.narrowest)] {
            let fixture = try await makeFixture(names)
            let browser = fixture.browser
            let open = try #require(fixture.chain.last)
            await browser.go(to: .folder(open))
            let shown = header(of: browser, isTouch: isTouch, size: size)
            defer { shown.close() }
            let targets = zip(names, fixture.chain).dropLast().filter { Self.element($0.0, in: shown) != nil }
            #expect(!targets.isEmpty)
            for (name, folder) in targets {
                for edge in isTouch ? [0.02, 0.98] : [0.5] {
                    let file = try await fixture.service.addFile(
                        named: "\(name) \(edge).txt", content: Data("made up".utf8), into: open)
                    await browser.reload()
                    let drag = try #require(browser.startDrag(of: [file]))
                    let window = header(of: browser, isTouch: isTouch, size: size)
                    defer { window.close() }
                    let place = try #require(Self.element(name, in: window)?.frame)
                    let point = CGPoint(x: place.midX, y: place.minY + place.height * edge)
                    let info = Drop(at: window.convertPoint(fromScreen: point), in: window)
                    defer { info.draggingPasteboard.releaseGlobally() }
                    try #require(info.perform(), "\(name) at \(edge) of the height of \(place)")
                    #expect(drag.takeForMove() == nil)
                    try await wait(for: "the move to \(name)") { !browser.items.contains { $0.id == file.id } }
                    #expect(try await fixture.service.children(of: folder).contains { $0.id == file.id })
                }
            }
        }
    }

    /// The sizes of the path and of the title on iPad from the smallest text to the largest one in a wide window.
    private nonisolated static let textSizes: [(path: CGFloat, title: CGFloat)] = [(12, 19), (13, 22), (19, 28)]

    private func title(of browser: VaultBrowser, _ size: (path: CGFloat, title: CGFloat), isTouch: Bool) -> some View {
        HeaderTitle(model: browser)
            .padding(.horizontal, HeaderView.edge).padding(.vertical, 16)
            .environment(\.isTouch, isTouch).environment(\.headerFonts, Self.fonts(size))
    }

    private static func fonts(_ size: (path: CGFloat, title: CGFloat)) -> HeaderFonts {
        HeaderFonts(path: .system(size: size.path), title: .system(size: size.title, weight: .semibold))
    }

    /// The header next to the sidebar of iPad: two thirds of a small iPad, iPad mini and iPad upright, iPad on its side.
    private nonisolated static let touchWidths = [678, 744, 820, 1180].map { CGFloat($0) - 280 - 1 }

    @Test(arguments: touchWidths) func pathHasRoomOnEveryIPad(width: CGFloat) async throws {
        let fixture = try await makeFixture(Self.long)
        let browser = fixture.browser
        await browser.go(to: .folder(try #require(fixture.chain.last)))
        for size in Self.textSizes {
            let window = window(
                with: HeaderView(model: browser, layout: .constant(.list), onPrompt: { _ in }, onImport: { _ in })
                    .environment(\.isTouch, true).environment(\.headerFonts, Self.fonts(size)),
                size: CGSize(width: width, height: 100))
            defer { window.close() }
            // The header learns its width only after the first layout.
            try await wait(for: "the room for the path") {
                Self.element("Import", in: window)?.frame.map {
                    window.convertFromScreen($0).maxX <= width - HeaderView.edge + 1
                } ?? false
            }
            let (menu, parent) = (
                Self.element("Folders Above", in: window)?.frame, Self.element("Signed", in: window)?.frame
            )
            #expect(try #require(menu).width >= 40)
            #expect(try #require(parent).width >= 30, "\(size)")
            #expect((Self.element("New Folder", in: window) == nil) == (width < 500))
        }
    }

    /// Nothing else moves because of the higher targets: the Mac has them just around the text.
    @Test(arguments: textSizes) func targetsForFingerAreHighEnough(path: CGFloat, title: CGFloat) async throws {
        for (names, width) in [(Self.short, 600), (Self.long, 300)] as [([String], CGFloat)] {
            let fixture = try await makeFixture(names)
            let browser = fixture.browser
            await browser.go(to: .folder(try #require(fixture.chain.last)))
            let views = [false, true].map { self.title(of: browser, (path, title), isTouch: $0) }
            let heights = views.map {
                NSHostingController(rootView: $0).sizeThatFits(in: CGSize(width: width, height: 500))
            }
            #expect(heights[0] == heights[1])
            let windows = views.map { window(with: $0, size: CGSize(width: width, height: heights[0].height)) }
            defer { for window in windows { window.close() } }
            func frame(_ label: String, in window: NSWindow) -> CGRect? {
                Self.element(label, in: window)?.frame.map { window.convertFromScreen($0) }
            }
            let name = try #require(names.last)
            #expect(try #require(frame(name, in: windows[0])) == frame(name, in: windows[1]))

            let labels = ["Folders Above"] + names.dropLast()
            let targets = labels.compactMap { frame($0, in: windows[1]) }
            #expect(targets.count >= 2 && targets.count == labels.count { frame($0, in: windows[0]) != nil })
            for target in targets {
                #expect(target.height >= 44)
                // Nothing above the header or in the list under it.
                #expect(target.minY >= 0 && target.maxY <= heights[0].height && target.minX >= 0)
            }
            for (left, right) in zip(targets, targets.dropFirst()) { #expect(left.maxX <= right.minX) }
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

    // MARK: List or grid

    private func unlocked(_ service: InMemoryVaultService, _ defaults: UserDefaults) async throws -> AppModel {
        let model = AppModel(
            service: service, sharingSource: SharingStub(), clipboard: RecoveryKeyClipboard(), defaults: defaults)
        await model.start()
        try await unlock(model)
        return model
    }

    private func unlock(_ model: AppModel) async throws {
        guard case .locked(let unlock) = model.phase else { throw CocoaError(.featureUnsupported) }
        unlock.password = "made-up password"
        await unlock.submit()
        guard case .unlocked = model.phase else { throw CocoaError(.featureUnsupported) }
    }

    /// The choice as the switch in the header shows it.
    private func isGrid(in window: NSWindow) throws -> Bool {
        let parts = try ["List", "Grid"].map { try #require(Self.element($0, in: window)?.isSelected) }
        try #require(parts[0] != parts[1])
        return parts[1]
    }

    @Test(arguments: [false, true]) func everyWindowHasChosenLayout(isTouch: Bool) async throws {
        let (service, defaults) = (InMemoryVaultService(password: "made-up password"), MemoryDefaults())
        func show(_ model: AppModel) -> NSWindow {
            window(
                with: RootView(model: model).environment(\.isTouch, isTouch), size: CGSize(width: 1000, height: 500))
        }
        let model = try await unlocked(service, defaults)
        let first = show(model)
        defer { first.close() }
        #expect(try !isGrid(in: first))
        #expect(try #require(Self.element("Grid", in: first)).press())
        try await wait(for: "the grid") { (try? isGrid(in: first)) == true }
        let second = show(model)
        defer { second.close() }
        #expect(try isGrid(in: second))

        await model.lock()
        try await unlock(model)
        let afterLock = show(model)
        defer { afterLock.close() }
        #expect(try isGrid(in: afterLock))

        await model.lock()
        let afterLaunch = show(try await unlocked(service, defaults))
        defer { afterLaunch.close() }
        #expect(try isGrid(in: afterLaunch))
    }

    // MARK: Pictures

    /// See `OffscreenRenderer`.
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func images() async throws {
        for (name, names) in [("short", Self.short), ("long", Self.long)] {
            let fixture = try await makeFixture(names)
            let browser = fixture.browser
            await browser.go(to: .folder(try #require(fixture.chain.last)))
            let view = MainWindowView(model: browser, layout: .constant(.list), onSettings: {})
            for width in [860, 1280] {
                try await OffscreenRenderer.render(
                    view, named: "path-\(name)-\(width)", size: CGSize(width: width, height: 500))
            }
            // The header has the width and the sizes of the text as on iPad; the sidebar is narrower on the Mac.
            for width in Self.touchWidths {
                for size in Self.textSizes {
                    try await OffscreenRenderer.render(
                        view.environment(\.isTouch, true).environment(\.headerFonts, Self.fonts(size)),
                        named: "path-\(name)-touch-\(Int(width))-text-\(Int(size.path))",
                        size: CGSize(width: width + Theme.Metrics.sidebarWidth + 1, height: 400), languages: ["cs"])
                }
            }
        }
    }

    // MARK: Accessibility and drops

    /// The element with the label, as VoiceOver finds it.
    private static func element(_ label: String, in window: NSWindow) -> AccessibleElement? {
        func find(in object: Any) -> AccessibleElement? {
            guard let element = AccessibleElement(object) else { return nil }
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
@MainActor struct AccessibleElement {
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
@MainActor final class Drop: NSObject, @preconcurrency NSDraggingInfo {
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

    /// The system asks the view that lies above the others.
    private var target: NSView? {
        guard let content = draggingDestinationWindow?.contentView else { return nil }
        return Self.targets(in: content).last { $0.bounds.contains($0.convert(draggingLocation, from: nil)) }
    }

    /// Returns whether something there takes it.
    func enter() -> Bool { target.map { !$0.draggingEntered(self).isEmpty } ?? false }

    func perform() -> Bool {
        guard enter(), let target else { return false }
        return target.prepareForDragOperation(self) && target.performDragOperation(self)
    }

    /// The views that take drops.
    private static func targets(in view: NSView) -> [NSView] {
        (view.registeredDraggedTypes.isEmpty ? [] : [view]) + view.subviews.flatMap(targets)
    }
}
#endif
