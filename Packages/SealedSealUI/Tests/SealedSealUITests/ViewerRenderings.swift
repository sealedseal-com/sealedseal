#if os(macOS)
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Images of the viewers for a visual check; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct ViewerRenderings {
    private static let longName = String(repeating: "-handover-protocol", count: 12)

    @Test func viewers() async throws {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 4 << 20)
        try await vault.unlock(password: "made up")
        for suffix in ["", Self.longName] {
            try await vault.addFile(named: "1\(suffix).jpg", content: ViewerContentTests.photo())
            try await vault.addFile(named: "2\(suffix).jpg", content: Data("damaged".utf8))
            let pages = ["Made up contract", "Second page"]
            try await vault.addFile(named: "3\(suffix).pdf", content: ViewerTests.pdf(pages: pages))
            let text = String(repeating: "Příliš žluťoučký kůň úpěl ďábelské ódy. ", count: 100)
            try await vault.addFile(named: "4\(suffix).txt", content: Data(text.utf8))
            try await vault.addFile(named: "5\(suffix).mov", content: await VideoViewerTests.video.value)
        }
        let items = try await vault.children(of: nil)
        for entry in items {
            for isNarrow in [false, true] {
                for isFullScreen in entry.name.hasSuffix(".mov") ? [false, true] : [false] {
                    try await render(entry, of: items, in: vault, isNarrow: isNarrow, isFullScreen: isFullScreen)
                }
            }
        }
    }

    private func render(
        _ entry: CatalogEntry, of items: [CatalogEntry], in vault: InMemoryVaultService, isNarrow: Bool,
        isFullScreen: Bool
    ) async throws {
        let name = [
            "viewer", entry.name.replacingOccurrences(of: Self.longName, with: "-long"), isNarrow ? "narrow" : "wide",
            isFullScreen ? "full-screen" : "window",
        ].joined(separator: "-")
        // A viewer that disappeared stays empty, so every image needs a new one.
        for language in ["en", "cs"] {
            let model = ViewerModel(
                service: vault, entry: entry, folderItems: items, folderName: "Contracts", onClose: {}, onLocked: {})
            model.isFullScreen = isFullScreen
            try await OffscreenRenderer.render(
                ViewerView(model: model).environment(\.isNarrow, isNarrow), named: name,
                size: isNarrow ? CGSize(width: 420, height: 700) : CGSize(width: 1280, height: 800),
                languages: [language]
            ) {
                switch model.content {
                case .loading: false
                case .video(let video): video.isReady
                default: true
                }
            }
        }
    }
}
#endif
