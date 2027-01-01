#if os(macOS)
import AVFoundation
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The size of an iPhone without the parts of the display that belong to the system.
struct PhoneSize: Sendable, CustomTestStringConvertible {
    let name: String
    /// Of the whole display.
    let height: CGFloat
    let safe: CGSize

    var isLandscape: Bool { safe.width > safe.height }
    var testDescription: String { name }

    static let all = [
        PhoneSize(name: "small-portrait", height: 667, safe: CGSize(width: 375, height: 647)),
        PhoneSize(name: "small-landscape", height: 375, safe: CGSize(width: 667, height: 375)),
        PhoneSize(name: "large-portrait", height: 956, safe: CGSize(width: 440, height: 860)),
        PhoneSize(name: "large-landscape", height: 440, safe: CGSize(width: 832, height: 419)),
    ]
}

/// Where the picture of a video is on iPhone, without a window. The Mac draws the texts a little smaller.
@MainActor @Suite(.serialized) struct VideoLayoutTests {
    static func phone(_ viewer: ViewerModel, _ phone: PhoneSize) -> some View {
        // A large iPhone is wide in landscape, a small one is not.
        ViewerView(model: viewer)
            .environment(\.isTouch, true)
            .environment(\.isNarrow, phone.safe.width < 700)
            .environment(\.verticalSizeClass, phone.isLandscape ? .compact : .regular)
            .environment(\.colorScheme, .dark)
            // They do not run without a window.
            .transaction { $0.disablesAnimations = true }
            .frame(width: phone.safe.width, height: phone.safe.height)
    }

    static func openVideo(_ content: Data) async throws -> ViewerModel {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 1 << 20)
        try await vault.unlock(password: "made up")
        // The header then also says where the file is stored.
        await vault.setSynchronized(true)
        // In a folder, so that all the buttons are there.
        let folder = try await vault.createFolder(named: "a", in: nil)
        let entry = try await vault.addFile(named: "a.mov", content: content, into: folder.id)
        return ViewerModel(
            service: vault, entry: entry, folderItems: [entry], folderName: nil, onClose: {}, onLocked: {})
    }

    static func wait(at location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        // The limit only ends a test that would wait forever.
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    private static func picture(in view: NSView) -> NSView? {
        if view.layer is AVPlayerLayer { return view }
        return view.subviews.lazy.compactMap { picture(in: $0) }.first
    }

    private struct Shown {
        let viewer: ViewerModel
        let video: VideoPlayerModel
        let host: NSHostingView<AnyView>

        @MainActor func turn(to phone: PhoneSize) {
            host.rootView = AnyView(VideoLayoutTests.phone(viewer, phone))
            host.frame = CGRect(origin: .zero, size: phone.safe)
            host.layoutSubtreeIfNeeded()
        }

        @MainActor var picture: NSView? {
            host.layoutSubtreeIfNeeded()
            return VideoLayoutTests.picture(in: host)
        }
    }

    private func show(on phone: PhoneSize) async throws -> Shown {
        let viewer = try await Self.openVideo(await VideoViewerTests.video.value)
        let host = NSHostingView(rootView: AnyView(Self.phone(viewer, phone)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(origin: .zero, size: phone.safe)
        host.layoutSubtreeIfNeeded()
        // The view loads the file when it appears.
        try await Self.wait {
            host.layoutSubtreeIfNeeded()
            guard case .video(let video) = viewer.content else { return false }
            return video.isReady && viewer.status != nil && Self.picture(in: host) != nil
        }
        guard case .video(let video) = viewer.content else { throw ViewerProblem.unreadable }
        return Shown(viewer: viewer, video: video, host: host)
    }

    @Test(arguments: PhoneSize.all) func videoHasMostOfTheHeight(phone: PhoneSize) async throws {
        let shown = try await show(on: phone)
        let share = try #require(shown.picture).frame.height / phone.height
        #expect(share > 0.7, "\(share)")
        shown.viewer.close()
    }

    /// The white symbol of the play button is in the middle. The picture itself is not drawn here.
    @Test(arguments: PhoneSize.all) func controlsDoNotChangeTheVideoInFullScreen(phone: PhoneSize) async throws {
        let shown = try await show(on: phone)
        let picture = try #require(shown.picture)
        shown.viewer.isFullScreen = true
        let whole = CGRect(origin: .zero, size: phone.safe)
        try await Self.wait { shown.picture?.frame == whole }
        #expect(!shown.video.controls.isShown)
        try await Self.wait { Self.middle(shown.host) < 0.1 }

        shown.video.controls.toggle()
        try await Self.wait { Self.middle(shown.host) > 0.8 }
        #expect(shown.picture?.frame == whole)
        #expect(shown.viewer.isFullScreen)

        shown.video.controls.toggle()
        try await Self.wait { Self.middle(shown.host) < 0.1 }
        #expect(shown.picture?.frame == whole)
        #expect(shown.viewer.isFullScreen)
        #expect(shown.picture === picture)
        shown.viewer.close()
    }

    private static func middle(_ view: NSView) -> Double {
        (try? Pixels(of: view))?.color(atX: 0.5, y: 0.5).luminance ?? .nan
    }

    @Test func turningKeepsPlayerAndFullScreen() async throws {
        let shown = try await show(on: PhoneSize.all[2])
        shown.video.seek(to: 4)
        let picture = try #require(shown.picture)
        for isFullScreen in [false, true] {
            shown.viewer.isFullScreen = isFullScreen
            for phone in [PhoneSize.all[3], PhoneSize.all[2]] {
                shown.turn(to: phone)
                try await Self.wait { shown.picture?.frame.width == phone.safe.width }
                #expect(shown.viewer.isFullScreen == isFullScreen)
                #expect(shown.video.time == 4)
                #expect(shown.picture === picture)
            }
        }
        guard case .video(let video) = shown.viewer.content else { throw ViewerProblem.unreadable }
        #expect(video === shown.video)
        shown.viewer.close()
    }
}
#endif
