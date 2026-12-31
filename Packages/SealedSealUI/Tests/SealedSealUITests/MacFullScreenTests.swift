#if os(macOS)
import AVFoundation
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// Photos and videos in full screen on the Mac. The window is never shown and only pretends to be in full screen.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct MacFullScreenTests {
    private final class Window: NSWindow {
        var isFull = false
        var requests = 0
        /// The animation then ends only when the test says so.
        var isSlow = false
        override var styleMask: NSWindow.StyleMask {
            get { isFull ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }

        override func toggleFullScreen(_ sender: Any?) {
            requests += 1
            let center = NotificationCenter.default
            center.post(
                name: isFull ? NSWindow.willExitFullScreenNotification : NSWindow.willEnterFullScreenNotification,
                object: self)
            if !isSlow { finish() }
        }

        func finish() {
            isFull.toggle()
            NotificationCenter.default.post(
                name: isFull ? NSWindow.didEnterFullScreenNotification : NSWindow.didExitFullScreenNotification,
                object: self)
        }
    }

    private enum Key: String {
        case f, escape = "\u{1B}", space = " ", left = "\u{F702}", right = "\u{F703}", plus = "+", zero = "0"

        var code: UInt16 {
            switch self {
            case .f: 3
            case .escape: 53
            case .space: 49
            case .left: 123
            case .right: 124
            case .plus: 24
            case .zero: 29
            }
        }
        var modifiers: NSEvent.ModifierFlags {
            switch self {
            case .left, .right: [.function, .numericPad]
            case .plus, .zero: .command
            default: []
            }
        }
    }

    private static let size = CGSize(width: 900, height: 700)

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        // The limit only ends a test that would wait forever.
        let end = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    private struct Shown {
        let viewer: ViewerModel
        let window: Window
        let host: NSView

        @MainActor var isFull: Bool {
            host.layoutSubtreeIfNeeded()
            return viewer.isFullScreen
        }

        /// Also lets the key go, which SwiftUI waits for before it takes another one.
        @MainActor func press(_ key: Key) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                host.layoutSubtreeIfNeeded()
                let event = try #require(
                    NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: key.modifiers,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: key.rawValue, charactersIgnoringModifiers: key.rawValue,
                        isARepeat: false, keyCode: key.code))
                // As the app does: a key with Command goes to the shortcuts first.
                if type == .keyDown, key.modifiers.contains(.command), window.performKeyEquivalent(with: event) {
                    continue
                }
                window.sendEvent(event)
            }
        }

        /// Straight to the view, because a window that is not shown passes no clicks on. For the same reason the
        /// double click on a photo, a gesture of SwiftUI, cannot be tested here.
        @MainActor func click(count: Int) throws {
            host.layoutSubtreeIfNeeded()
            let place = CGPoint(x: 450, y: 450)
            let view = try #require(host.hitTest(place) as? PictureClicks.ClickView)
            for number in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(
                        NSEvent.mouseEvent(
                            with: type, location: place, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, eventNumber: number, clickCount: number, pressure: 1))
                    if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                }
            }
        }
    }

    private func show(_ viewer: ViewerModel, above: some View = EmptyView()) -> Shown {
        let window = Window(
            contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(
            rootView: ViewerView(model: viewer).overlay(alignment: .top) { above }
                .environment(\.colorScheme, .dark).transaction { $0.disablesAnimations = true })
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: Self.size)
        host.layoutSubtreeIfNeeded()
        return Shown(viewer: viewer, window: window, host: host)
    }

    /// `nil` is a damaged photo.
    private func showPhotos(_ photos: [Data?], above: some View = EmptyView()) async throws -> Shown {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 4 << 20)
        try await vault.unlock(password: "made up")
        for (number, photo) in photos.enumerated() {
            try await vault.addFile(named: "\(number).jpg", content: photo ?? Data("damaged".utf8))
        }
        let items = try await vault.children(of: nil)
        let viewer = ViewerModel(
            service: vault, entry: items[0], folderItems: items, folderName: nil, onClose: {}, onLocked: {})
        let shown = show(viewer, above: above)
        try await wait { viewer.photo != nil }
        return shown
    }

    private func showVideo() async throws -> (Shown, VideoPlayerModel) {
        let viewer = try await VideoLayoutTests.openVideo(await VideoViewerTests.video.value)
        let shown = show(viewer)
        try await wait {
            if case .video(let video) = viewer.content { video.isReady } else { false }
        }
        guard case .video(let video) = viewer.content else { throw ViewerProblem.unreadable }
        video.volume = 0
        // However late the test looks, the video still plays.
        video.player.actionAtItemEnd = .none
        return (shown, video)
    }

    // MARK: The window

    @Test func fileTakesWindowThereAndBack() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo()])
        try shown.press(.f)
        #expect(shown.isFull && shown.window.isFull)
        try shown.press(.f)
        #expect(!shown.isFull && !shown.window.isFull)
        #expect(shown.window.requests == 2)
        shown.viewer.close()
    }

    @Test func windowAlreadyInFullScreenStaysThere() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo()])
        shown.window.toggleFullScreen(nil)
        #expect(!shown.isFull)
        try shown.press(.f)
        #expect(shown.isFull)
        try shown.press(.escape)
        #expect(!shown.isFull && shown.window.isFull && shown.viewer.photo != nil)
        #expect(shown.window.requests == 1)
        shown.viewer.close()
    }

    @Test func leavingBySystemShowsInterface() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo()])
        shown.viewer.toggleFullScreen()
        shown.window.toggleFullScreen(nil)
        #expect(!shown.isFull && !shown.window.isFull && shown.window.requests == 2)
        // The next one starts from the beginning.
        shown.viewer.toggleFullScreen()
        #expect(shown.isFull && shown.window.isFull && shown.window.requests == 3)
        shown.viewer.close()
    }

    @Test func changeOfMindDuringAnimation() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo()])
        shown.window.isSlow = true
        shown.viewer.toggleFullScreen()
        shown.viewer.toggleFullScreen()
        #expect(shown.window.requests == 1)
        shown.window.finish()
        #expect(shown.window.requests == 2 && !shown.isFull)
        shown.viewer.toggleFullScreen()
        #expect(shown.window.requests == 2)
        shown.window.finish()
        #expect(shown.window.requests == 3 && shown.isFull)
        shown.window.finish()
        #expect(shown.window.isFull && shown.window.requests == 3)
        shown.viewer.close()
    }

    // MARK: Keys and clicks

    @Test func escapeLeavesOnlyFullScreenFirst() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo()])
        try shown.press(.f)
        try shown.press(.escape)
        #expect(!shown.isFull && !shown.window.isFull && shown.viewer.photo != nil)
        try shown.press(.escape)
        guard case .closed = shown.viewer.content else { return #expect(Bool(false), "Still open") }
    }

    @Test func keysBelongToFocusedTextField() async throws {
        let text = NSTextField()
        let shown = try await showPhotos(
            [ViewerContentTests.photo(), ViewerContentTests.photo()], above: TextFieldView(field: text))
        shown.host.layoutSubtreeIfNeeded()
        #expect(shown.window.makeFirstResponder(text))
        try shown.press(.f)
        #expect(!shown.isFull && text.currentEditor()?.string == "f")
        shown.viewer.toggleFullScreen()
        shown.host.layoutSubtreeIfNeeded()
        try shown.press(.f)
        try shown.press(.left)
        try shown.press(.right)
        #expect(shown.isFull && text.currentEditor()?.string == "ff" && shown.viewer.photoIndex == 0)
        #expect(shown.window.makeFirstResponder(nil))
        try shown.press(.f)
        #expect(!shown.isFull)
        shown.viewer.close()
    }

    private struct TextFieldView: NSViewRepresentable {
        let field: NSTextField
        func makeNSView(context: Context) -> NSTextField { field }
        func updateNSView(_ view: NSTextField, context: Context) {}
    }

    @Test func photosArePagedAndZoomedInFullScreen() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo(), nil, ViewerContentTests.photo()])
        let viewer = shown.viewer
        try shown.press(.f)
        #expect(shown.isFull)
        #expect(!viewer.controls.isShown)
        try shown.press(.plus)
        #expect(viewer.zoom.chosen != nil)
        try shown.press(.zero)
        #expect(viewer.zoom.chosen == nil)
        try shown.press(.right)
        try await wait { if case .failed = viewer.content { true } else { false } }
        #expect(shown.isFull && viewer.photoIndex == 1)
        try shown.press(.right)
        try await wait { viewer.photo != nil }
        #expect(shown.isFull && viewer.photoIndex == 2)
        try shown.press(.left)
        try await wait { viewer.photoIndex == 1 }
        #expect(shown.isFull && !viewer.controls.isShown && shown.window.requests == 1)
        viewer.close()
    }

    @Test(arguments: [false, true]) func clicksOnVideo(isPlaying: Bool) async throws {
        let (shown, video) = try await showVideo()
        if isPlaying {
            video.togglePlayback()
            try await wait { video.isPlaying }
        }
        var changes = 0
        let observation = video.player.observe(\.rate) { _, _ in MainActor.assumeIsolated { changes += 1 } }
        for isFull in [true, false] {
            try shown.click(count: 2)
            try await wait { shown.isFull == isFull }
            // A single click would come only after this time.
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
            #expect(video.isPlaying == isPlaying && changes == 0)
        }
        observation.invalidate()
        try shown.click(count: 1)
        try await wait { video.isPlaying != isPlaying }
        #expect(!shown.isFull)
        shown.viewer.close()
    }

    /// Another app can come forward while a click still waits for a second one.
    @Test func coverCancelsWaitingClick() async throws {
        let (shown, video) = try await showVideo()
        try shown.click(count: 1)
        // What the cover does.
        shown.viewer.pause()
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.2))
        #expect(!video.isPlaying && video.player.rate == 0)
        shown.viewer.close()
    }

    /// The shortcuts of the buttons that come and go with full screen.
    @Test func keysWorkAfterEveryChange() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo(), ViewerContentTests.photo()])
        for isFull in [true, false, true, false] {
            try shown.press(.f)
            #expect(shown.isFull == isFull)
            try shown.press(.plus)
            #expect(shown.viewer.zoom.chosen != nil)
            try shown.press(.zero)
            #expect(shown.viewer.zoom.chosen == nil)
            let index = isFull ? 1 : 0
            try shown.press(isFull ? .right : .left)
            try await wait { shown.viewer.photoIndex == index && shown.viewer.photo != nil }
        }
        shown.viewer.close()

        let (other, video) = try await showVideo()
        for isFull in [true, false, true, false] {
            try other.press(.f)
            #expect(other.isFull == isFull)
            try other.press(.right)
            #expect(video.time > 0)
            try other.press(.left)
            try await wait { !video.isSeeking }
            #expect(video.time == 0)
            for isPlaying in [true, false] {
                try other.press(.space)
                try await wait { video.isPlaying == isPlaying }
            }
            video.seek(to: 0)
        }
        other.viewer.close()
    }

    @Test func keysOfVideoWorkWithHiddenControls() async throws {
        let (shown, video) = try await showVideo()
        video.togglePlayback()
        try await wait { video.isPlaying }
        try shown.press(.f)
        #expect(shown.isFull && shown.window.isFull && !video.controls.isShown)
        let time = video.time
        try shown.press(.right)
        #expect(video.time > time)
        try shown.press(.left)
        #expect(video.time < time + 5 && !video.controls.isShown)
        try shown.press(.space)
        try await wait { !video.isPlaying }
        // A paused video has them.
        try await wait { shown.isFull && video.controls.isShown }
        try shown.press(.escape)
        #expect(!shown.isFull && !shown.window.isFull && video.isReady)
        shown.viewer.close()
    }

    // MARK: The size of the picture

    @Test func controlsDoNotMovePhoto() async throws {
        let shown = try await showPhotos([ViewerContentTests.photo(width: 900, height: 700)])
        shown.viewer.toggleFullScreen()
        // The photo has the whole window, so its colors reach the corners, where the controls are not.
        func isWhole() throws -> Bool {
            let pixels = try Pixels(of: shown.host)
            return (0..<4).allSatisfy {
                Sample.isColor($0, pixels.color(atX: $0 % 2 == 0 ? 0.01 : 0.99, y: $0 < 2 ? 0.01 : 0.99))
            }
        }
        func bar() throws -> Pixels.RGB { try Pixels(of: shown.host).color(atX: 0.5, y: 0.93) }
        try await wait { (try? isWhole()) == true }
        let empty = try bar()
        shown.viewer.controls.show()
        try await wait { ((try? bar())?.distance(to: empty) ?? 0) > 0.1 }
        #expect(try isWhole())
        shown.viewer.controls.hide()
        try await wait { ((try? bar())?.distance(to: empty) ?? 1) < 0.05 }
        #expect(try isWhole())
        shown.viewer.close()
    }

    private static func picture(in view: NSView) -> NSView? {
        if view.layer is AVPlayerLayer { return view }
        return view.subviews.lazy.compactMap { picture(in: $0) }.first
    }

    @Test func controlsDoNotMoveVideo() async throws {
        let (shown, video) = try await showVideo()
        let picture = try #require(Self.picture(in: shown.host))
        #expect(picture.frame.height < Self.size.height)
        video.togglePlayback()
        try await wait { video.isPlaying }
        shown.viewer.toggleFullScreen()
        try await wait {
            shown.host.layoutSubtreeIfNeeded()
            return picture.frame.size == Self.size
        }
        for isShown in [true, false] {
            if isShown { video.controls.show() } else { video.controls.hide() }
            shown.host.layoutSubtreeIfNeeded()
            #expect(video.controls.isShown == isShown && picture.frame.size == Self.size)
        }
        #expect(Self.picture(in: shown.host) === picture)
        shown.viewer.close()
    }

    // MARK: The lock and the cover

    @Test(arguments: [false, true]) func lockAndCoverInFullScreen(isVideo: Bool) async throws {
        let vault = InMemoryVaultService(password: "made up", chunkSize: 4 << 20)
        let app = AppModel(service: vault)
        await app.start()
        guard case .locked(let unlock) = app.phase else { return #expect(Bool(false)) }
        unlock.password = "made up"
        await unlock.submit()
        let content =
            isVideo ? try await VideoViewerTests.video.value : try ViewerContentTests.photo(width: 900, height: 700)
        let file = try await vault.addFile(named: isVideo ? "a.mov" : "a.jpg", content: content)
        guard case .unlocked(let browser) = app.phase else { return #expect(Bool(false)) }
        await browser.reload()
        await browser.open(file.id)
        let viewer = try #require(app.viewer)
        await viewer.load()
        let controls = viewer.controls
        var pointer: [Bool] = []
        controls.hidePointer = { pointer.append($0) }
        viewer.isFullScreen = true
        controls.isPlaying = true
        controls.pointerMoved(to: .zero)
        controls.hide()
        #expect(pointer == [true])

        let host = NSHostingView(rootView: RootView(model: app))
        host.frame = CGRect(origin: .zero, size: Self.size)
        if !isVideo {
            func hasPhoto() -> Bool {
                (try? Pixels(of: host)).map { Sample.isColor(0, $0.color(atX: 0.05, y: 0.05)) } ?? false
            }
            try await wait { hasPhoto() }
            app.isCovered = true
            // At once, without waiting for any animation.
            #expect(!hasPhoto())
        }
        await app.lock()
        #expect(app.viewer == nil && !viewer.isFullScreen && viewer.photo == nil)
        #expect(pointer == [true, false])
    }

    @Test func closingFailedVideoShowsWayBack() async throws {
        let (shown, _) = try await showVideo()
        shown.viewer.toggleFullScreen()
        shown.viewer.close()
        #expect(!shown.isFull)
        // Escape goes back, as in any window.
        try shown.press(.escape)
        #expect(!shown.isFull)
    }
}
#endif
