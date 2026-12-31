#if os(macOS)
import AppKit
import SwiftUI

/// Keeps the window of the Mac and the full screen of an open file together. The window can be in full screen also
/// without the file, by the green button; the file then only hides and shows the interface around it.
@MainActor
final class FullScreenWindow: NSObject {
    private weak var viewer: ViewerModel?
    private weak var window: NSWindow?
    /// The file put the window into full screen, so it also takes it back.
    private var isOurs = false
    /// The animation of the system, during which it ignores other requests.
    private var isChanging = false

    init(viewer: ViewerModel) {
        self.viewer = viewer
    }

    func attach(_ window: NSWindow?) {
        guard window !== self.window else { return }
        let center = NotificationCenter.default
        center.removeObserver(self)
        self.window = window
        (isOurs, isChanging) = (false, false)
        guard let window else { return }
        for (name, selector) in [
            (NSWindow.willEnterFullScreenNotification, #selector(willEnter)),
            (NSWindow.didEnterFullScreenNotification, #selector(didFinish)),
            (NSWindow.willExitFullScreenNotification, #selector(willExit)),
            (NSWindow.didExitFullScreenNotification, #selector(didFinish)),
        ] {
            center.addObserver(self, selector: selector, name: name, object: window)
        }
    }

    func toggle() {
        viewer?.isFullScreen.toggle()
        follow()
    }

    private func follow() {
        guard let viewer, let window, !isChanging else { return }
        let isWindowFull = window.styleMask.contains(.fullScreen)
        if viewer.isFullScreen, !isWindowFull {
            isOurs = true
            window.toggleFullScreen(nil)
        } else if !viewer.isFullScreen, isWindowFull, isOurs {
            isOurs = false
            window.toggleFullScreen(nil)
        }
    }

    @objc private func willEnter() { isChanging = true }

    /// Also the way of the system, for example the green button.
    @objc private func willExit() {
        (isOurs, isChanging) = (false, true)
        viewer?.isFullScreen = false
    }

    /// The user may have changed their mind during the animation.
    @objc private func didFinish() {
        isChanging = false
        follow()
    }
}

/// Tells in which window it is.
struct WindowReader: NSViewRepresentable {
    final class ReaderView: NSView {
        var onChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onChange?(window)
        }
    }

    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}
}
#endif
