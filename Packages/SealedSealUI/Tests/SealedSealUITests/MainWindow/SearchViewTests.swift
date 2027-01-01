#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The search in the window, drawn without one.
@MainActor @Suite struct SearchViewTests {
    private func makeBrowser(itemCount: Int) async throws -> VaultBrowser {
        let service = InMemoryVaultService(password: "made up")
        try await service.unlock(password: "made up")
        let hooked = HookedVault(service)
        let items = (0..<itemCount).map {
            CatalogEntry(
                id: FileID(), parentID: nil, name: String(format: "file %05d.txt", $0), kind: .text, layout: nil,
                createdAt: .now, modifiedAt: .now)
        }
        await hooked.setMadeUpItems(items, thumbnail: Data())
        let browser = VaultBrowser(service: hooked, onOpenFile: { _ in }, onLocked: {})
        await browser.reload()
        return browser
    }

    private func host(_ browser: VaultBrowser) -> NSHostingView<some View> {
        let size = CGSize(width: 900, height: 720)
        let host = NSHostingView(
            rootView: MainWindowView(model: browser, layout: .constant(.list))
                .frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func wait(for host: NSView, until condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < end {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func cancelReturnsToThePlaceInTheFolder() async throws {
        let browser = try await makeBrowser(itemCount: 1000)
        let host = host(browser)
        // Never shown; without a window a scroll view does not scroll.
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        let item = browser.items[500].id
        try await wait(for: host) { browser.visibleItems.contains(browser.items[0].id) }
        browser.scrollRequest = ScrollRequest(id: item, isAtTop: true)
        try await wait(for: host) {
            browser.visibleItems.contains(item) && !browser.visibleItems.contains(browser.items[490].id)
        }
        browser.search(for: "file 0000")
        await browser.indexing?.value
        #expect(browser.items.count == 10)
        try await wait(for: host) { browser.visibleItems.contains(browser.items[0].id) }
        browser.endSearch()
        try await wait(for: host) { browser.visibleItems.contains(item) }
        #expect(!browser.visibleItems.contains(browser.items[0].id))
    }

    /// After a click on a result the field does not get the key.
    @Test func escapeEndsTheSearchWithoutFocusInTheField() async throws {
        let browser = try await makeBrowser(itemCount: 3)
        let host = host(browser)
        // Never shown.
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        browser.search(for: "file")
        await browser.indexing?.value
        #expect(browser.isShowingResults)
        let escape = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
            ))
        window.makeFirstResponder(nil)
        let end = ContinuousClock.now + .seconds(10)
        while browser.isShowingResults, ContinuousClock.now < end {
            host.layoutSubtreeIfNeeded()
            _ = window.performKeyEquivalent(with: escape)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!browser.isShowingResults && browser.search.text.isEmpty)
    }

    /// The whole work of the main actor after a key: the search and the new rows.
    @Test func typingInLargeVaultIsSmooth() async throws {
        let browser = try await makeBrowser(itemCount: 10_000)
        let host = host(browser)
        browser.search(for: "f")
        await browser.indexing?.value
        try await wait(for: host) { browser.isShowingResults && browser.scrollRequest == nil }
        var times: [Duration] = []
        for text in ["fi", "file", "file 0", "file 00", "file 009", "file 00", "file", "f"] {
            times.append(
                ContinuousClock().measure {
                    browser.search(for: text)
                    host.layoutSubtreeIfNeeded()
                })
            await Task.yield()
        }
        print("10,000 items on the screen: \(times)")
        // Other tests may take the machine for a moment, so one slow key says nothing.
        #expect(times.sorted()[times.count / 2] < .milliseconds(500))
    }

    /// The folder fits into the row of the Mac; on iPhone and iPad it adds a line.
    @Test func resultSaysItsFolder() async throws {
        let browser = try await makeBrowser(itemCount: 3)
        func height(isTouch: Bool) -> CGFloat {
            let row = ItemRow(model: browser, entry: browser.items[0], isSelected: false)
                .environment(\.isTouch, isTouch).environment(\.isNarrow, isTouch)
            return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: 800, height: 1000)).height
        }
        let (mac, phone) = (height(isTouch: false), height(isTouch: true))
        browser.search(for: "file")
        await browser.indexing?.value
        #expect(browser.folderNames(above: browser.items[0].id) == [])
        #expect(height(isTouch: false) == mac && height(isTouch: true) > phone)
    }
}
#endif
