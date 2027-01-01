#if os(macOS)
import AppKit

@testable import SealedSealUI

/// A window that only says it is on the screen; it is never put there.
final class WindowStub: NSWindow {
    var isShown = true
    var isInDock = false
    override var isVisible: Bool { isShown }
    override var isMiniaturized: Bool { isInDock }

    convenience init() {
        self.init(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered,
            defer: true)
        isReleasedWhenClosed = false
    }
}

/// The settings window with locks that never lock.
@MainActor func macSettings(_ model: AppModel) -> SettingsView {
    let defaults = MemoryDefaults()
    let autoLock = AutoLock(defaults: defaults, onExpire: {})
    return SettingsView(
        model: model, autoLock: autoLock,
        backgroundLock: BackgroundLock(model: model, autoLock: autoLock, defaults: defaults))
}
#endif
