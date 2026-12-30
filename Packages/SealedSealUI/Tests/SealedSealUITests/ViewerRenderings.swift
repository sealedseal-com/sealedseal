#if os(macOS)
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Images of the viewers for a visual check; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct ViewerRenderings {
    @Test func viewers() async throws {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 4 << 20)
        try await vault.unlock(password: "made up")
        try await vault.addFile(named: "1.jpg", content: ViewerContentTests.photo())
        try await vault.addFile(named: "2.jpg", content: Data("damaged".utf8))
        let pages = ["Made up contract", "Second page"]
        try await vault.addFile(named: "3.pdf", content: ViewerTests.pdf(pages: pages))
        let text = String(repeating: "Příliš žluťoučký kůň úpěl ďábelské ódy. ", count: 100)
        try await vault.addFile(named: "4.txt", content: Data(text.utf8))
        try await vault.addFile(named: "5.mov", content: await VideoViewerTests.video.value)
        let items = try await vault.children(of: nil)
        for entry in items {
            // A viewer that disappeared stays empty, so every image needs a new one.
            for language in ["en", "cs"] {
                let model = ViewerModel(
                    service: vault, entry: entry, folderItems: items, folderName: "Contracts", onClose: {},
                    onLocked: {})
                try await OffscreenRenderer.render(
                    ViewerView(model: model), named: "viewer-\(entry.name)", languages: [language]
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
}
#endif
