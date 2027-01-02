#if os(macOS)
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// Images of the viewers for a visual check; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct ViewerRenderings {
    private static let longName = String(repeating: "-handover-protocol", count: 12)

    @Test func viewers() async throws {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 4 << 20)
        try await vault.unlock(password: "made up")
        let taken = Date(timeIntervalSince1970: 1_692_000_000)
        for suffix in ["", Self.longName] {
            try await vault.addFile(named: "1\(suffix).jpg", content: ViewerContentTests.photo(), originalDate: taken)
            try await vault.addFile(named: "2\(suffix).jpg", content: Data("damaged".utf8), originalDate: taken)
            let pages = ["Made up contract", "Second page"]
            try await vault.addFile(
                named: "3\(suffix).pdf", content: ViewerTests.pdf(pages: pages), originalDate: taken)
            let text = String(repeating: "Příliš žluťoučký kůň úpěl ďábelské ódy. ", count: 100)
            try await vault.addFile(named: "4\(suffix).txt", content: Data(text.utf8), originalDate: taken)
            try await vault.addFile(
                named: "5\(suffix).mov", content: await VideoViewerTests.video.value, originalDate: taken)
            try await vault.addFile(named: "6\(suffix).docx", content: Data(count: 48_000), originalDate: taken)
        }
        let items = try await vault.children(of: nil)
        for entry in items {
            for isNarrow in [false, true] {
                for isFullScreen in [.photo, .video].contains(entry.kind) ? [false, true] : [false] {
                    try await render(entry, of: items, in: vault, isNarrow: isNarrow, isFullScreen: isFullScreen)
                }
            }
        }
    }

    /// `AVPlayerLayer` is not drawn here, so the controls are also shown over a white picture.
    @Test func videoOnPhone() async throws {
        let opened = try await VideoLayoutTests.openVideo(await VideoViewerTests.video.value)
        await opened.load()
        guard case .video(let video) = opened.content else { throw ViewerProblem.unreadable }
        video.controls.show()
        video.isMuted = true
        for phone in PhoneSize.all {
            let view = Color.white.overlay { FullScreenControlsView(model: video) {} }.environment(\.isTouch, true)
            try await OffscreenRenderer.render(
                view.transaction { $0.disablesAnimations = true }, named: "phone-\(phone.name)-white", size: phone.safe,
                languages: ["cs"]
            ) { video.isReady }
            for state in ["window", "full-screen", "full-screen-controls"] {
                for language in ["en", "cs"] {
                    let viewer = try await VideoLayoutTests.openVideo(await VideoViewerTests.video.value)
                    viewer.isFullScreen = state != "window"
                    try await OffscreenRenderer.render(
                        VideoLayoutTests.phone(viewer, phone), named: "phone-\(phone.name)-\(state)", size: phone.safe,
                        languages: [language]
                    ) {
                        guard case .video(let video) = viewer.content, video.isReady, viewer.status != nil else {
                            return false
                        }
                        if state.hasSuffix("controls") { video.controls.show() }
                        return true
                    }
                }
            }
        }
    }

    /// The same as `videoOnPhone` for the Mac, also without the controls.
    @Test func videoOnMac() async throws {
        let opened = try await VideoLayoutTests.openVideo(await VideoViewerTests.video.value)
        await opened.load()
        guard case .video(let video) = opened.content else { throw ViewerProblem.unreadable }
        for isShown in [true, false] {
            if isShown { video.controls.show() } else { video.controls.hide() }
            try await OffscreenRenderer.render(
                Color.white.overlay { FullScreenControlsView(model: video) {} },
                named: "mac-video-white-\(isShown ? "controls" : "alone")"
            ) { video.isReady }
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
                ViewerView(model: model).environment(\.isNarrow, isNarrow)
                    // They do not run without a window.
                    .transaction { $0.disablesAnimations = true }, named: name,
                size: isNarrow ? CGSize(width: 420, height: 700) : CGSize(width: 1280, height: 800),
                languages: [language]
            ) {
                if isFullScreen { model.controls.show() }
                return switch model.content {
                case .loading: false
                case .video(let video): video.isReady
                default: true
                }
            }
        }
    }
}
#endif
