#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// Details of the design that are checked on pixels, without a window.
@MainActor @Suite(.serialized) struct LookTests {
    /// The accent color, also dimmed at the edge of a thin line. Nothing else in the viewers is teal.
    private static func isAccent(_ color: Pixels.RGB) -> Bool {
        min(color.green, color.blue) - color.red > 0.15 && abs(color.green - color.blue) < 0.1
    }

    private func host(_ view: some View, width: CGFloat, height: CGFloat) -> NSView {
        let host = NSHostingView(
            rootView: view.environment(\.colorScheme, .dark).frame(width: width, height: height)
                .background(Theme.Colors.background))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func openViewer(_ name: String, _ content: Data) async throws -> ViewerModel {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 1 << 20)
        try await vault.unlock(password: "made up")
        let entry = try await vault.addFile(named: name, content: content)
        let model = ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {}, onLocked: {})
        await model.load()
        return model
    }

    /// The rows of the picture, from the top, that contain the accent color.
    private func accentRows(_ pixels: Pixels) -> [Double] {
        (0..<pixels.height).filter { row in
            (0..<pixels.width).contains { Self.isAccent(pixels[$0, row]) }
        }.map { Double($0) / Double(pixels.height) }
    }

    @Test(arguments: [true, false]) func primaryButtonIsReadable(isEnabled: Bool) throws {
        let button = Button("Create vault") {}.buttonStyle(.themePrimary).disabled(!isEnabled)
        // Smaller than the button, so that only its inside is visible.
        let pixels = try Pixels(of: host(button.fixedSize(), width: 80, height: 30))
        let luminance = pixels.all.map(\.luminance)
        let contrast = try (#require(luminance.max()) + 0.05) / (#require(luminance.min()) + 0.05)
        #expect(contrast >= 4.5, "\(contrast)")
    }

    @Test func slidersOfPlayerUseAccent() async throws {
        let model = try await openViewer("a.mov", await VideoViewerTests.video.value)
        guard case .video(let video) = model.content else { return #expect(Bool(false), "\(model.content)") }
        for _ in 0..<1000 where !video.isReady { try await Task.sleep(for: .milliseconds(10)) }
        try #require(video.isReady)
        let view = VideoView(model: video, isFullScreen: .constant(false)) { EmptyView() }
        let pixels = try Pixels(of: host(view, width: 900, height: 600))
        // The volume slider is full; the label above the picture has the accent color too.
        #expect(accentRows(pixels).contains { $0 > 0.8 })
        #expect(!pixels.all.contains { $0.blue > 0.8 && $0.red < 0.3 && $0.green < 0.6 })
        model.close()
    }

    @Test func labelDoesNotCoverPageOfPDF() async throws {
        let model = try await openViewer("a.pdf", ViewerContentTests.pdf(pages: 1))
        // The view loads the file again when it appears.
        let host = host(ViewerView(model: model), width: 900, height: 700)
        var shown: NSView?
        for _ in 0..<1000 where shown == nil {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
            if case .pdf(let pdf) = model.content { shown = pdf.view }
        }
        let view = try #require(shown)
        let frame = view.convert(view.bounds, to: host)
        let top = (host.isFlipped ? frame.minY : host.bounds.height - frame.maxY) / host.bounds.height
        let rows = accentRows(try Pixels(of: host))
        #expect(!rows.isEmpty)
        #expect(rows.allSatisfy { $0 < top }, "\(top)")
        model.close()
    }

    @Test func emptyVaultShowsNoSizes() async throws {
        let service = InMemoryVaultService(password: "made up", chunkSize: 1 << 20)
        try await service.unlock(password: "made up")
        let browser = VaultBrowser(service: service, onLocked: {})
        await browser.reload()
        #expect(browser.usage != nil)
        #expect(browser.shownUsage == nil)
        try await service.addFile(named: "a.txt", content: Data(count: 10))
        await browser.reload()
        #expect(browser.shownUsage == StorageUsage(vaultBytes: 10, localBytes: 10))
    }
}
#endif
