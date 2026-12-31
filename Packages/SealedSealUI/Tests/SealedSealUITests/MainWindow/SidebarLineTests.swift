#if os(macOS)
import AppKit
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The line next to the sidebar in a whole window with its title bar, which is never shown.
@MainActor @Suite(.timeLimit(.minutes(1))) struct SidebarLineTests {
    private let vault = InMemoryVaultService(password: "made up")

    /// Like the window that SwiftUI makes for the app: the content reaches under the title bar.
    private func window(with model: AppModel, size: CGSize = CGSize(width: 900, height: 720)) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: RootView(model: model))
        window.setContentSize(size)
        return window
    }

    private func unlockedModel() async throws -> (AppModel, VaultBrowser) {
        let model = AppModel(service: vault)
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw CancellationError() }
        unlock.password = "made up"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw CancellationError() }
        return (model, browser)
    }

    /// For every row of the content, from the top edge of the window, whether the line is there and only there.
    private func rowsWithLine(in window: NSWindow) throws -> [Bool] {
        let content = try #require(window.contentView)
        let pixels = try Pixels(of: content)
        let scale = pixels.width / Int(content.bounds.width)
        let start = Int(Theme.Metrics.sidebarWidth) * scale
        let sample = NSHostingView(rootView: Theme.Colors.border)
        sample.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
        let color = try Pixels(of: sample)[1, 1]
        func isLine(_ column: Int, _ row: Int) -> Bool { pixels[column, row].distance(to: color) < 0.01 }
        return (0..<pixels.height).map { row in
            (start..<start + scale).allSatisfy { isLine($0, row) } && !isLine(start - 1, row)
        }
    }

    private func titleBarHeight(of window: NSWindow) throws -> CGFloat {
        try #require(window.contentView).bounds.height - window.contentLayoutRect.height
    }

    @Test(arguments: [CGSize(width: 860, height: 720), CGSize(width: 1280, height: 800)])
    func lineHasWholeHeightOfWindow(size: CGSize) async throws {
        let (model, _) = try await unlockedModel()
        let window = window(with: model, size: size)
        defer { window.close() }
        // Otherwise the test would say nothing about the title bar.
        #expect(try titleBarHeight(of: window) > 20)
        let rows = try rowsWithLine(in: window)
        let missing = rows.indices.filter { !rows[$0] }
        #expect(missing.isEmpty, "\(missing.count) of \(rows.count) rows, the first \(missing.first ?? 0)")
    }

    @Test func titleBarStillGetsTheMouse() async throws {
        let (model, _) = try await unlockedModel()
        let window = window(with: model)
        defer { window.close() }
        let content = try #require(window.contentView)
        let frame = try #require(content.superview)
        frame.layoutSubtreeIfNeeded()
        let middle = frame.bounds.height - (try titleBarHeight(of: window)) / 2
        let onLine = frame.hitTest(CGPoint(x: Theme.Metrics.sidebarWidth + 0.5, y: middle))
        #expect(onLine != nil)
        #expect(onLine === frame.hitTest(CGPoint(x: Theme.Metrics.sidebarWidth + 60, y: middle)))
        #expect(onLine.map { !$0.isDescendant(of: content) } == true)
    }

    @Test func lineStartsUnderBannerWithDamagedKey() async throws {
        await vault.damageRecoveryPart()
        let (model, _) = try await unlockedModel()
        await model.keys.checkRecoveryKey()
        try #require(model.keys.isRecoveryKeyDamaged)
        let window = window(with: model)
        defer { window.close() }
        let rows = try rowsWithLine(in: window)
        let scale = rows.count / Int(try #require(window.contentView).bounds.height)
        let first = try #require(rows.firstIndex(of: true))
        #expect(first > (Int(try titleBarHeight(of: window)) + 20) * scale)
        #expect(!rows[first...].contains(false))
    }

    @Test func noLineWithoutSidebar() async throws {
        let (model, browser) = try await unlockedModel()
        let file = try await vault.addFile(named: "a.txt", content: Data("made up".utf8))
        await browser.reload()
        await browser.open(file.id)
        #expect(model.viewer != nil)
        let viewer = window(with: model)
        defer { viewer.close() }
        #expect(try !rowsWithLine(in: viewer).contains(true))

        await model.lock()
        let locked = window(with: model)
        defer { locked.close() }
        #expect(try !rowsWithLine(in: locked).contains(true))
    }
}
#endif
