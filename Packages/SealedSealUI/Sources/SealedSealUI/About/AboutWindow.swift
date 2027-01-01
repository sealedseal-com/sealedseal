#if os(macOS)
import AppKit
import SwiftUI

/// The item About SealedSeal in the menu of the app, in the place of the one of the system.
public struct AboutCommands: Commands {
    private let about: AboutPresenter

    public init(about: AboutPresenter) {
        self.about = about
    }

    public var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(.about("About SealedSeal"), systemImage: "info.circle") { about.show() }
        }
    }
}

/// Owns the only About window.
@MainActor
public final class AboutPresenter {
    private let makeWindow: () -> AboutWindow
    private lazy var window = makeWindow()

    public convenience init(bundle: Bundle) {
        self.init { AboutWindow(info: AboutInfo(value: bundle.object(forInfoDictionaryKey:))) }
    }

    init(makeWindow: @escaping () -> AboutWindow) {
        self.makeWindow = makeWindow
    }

    public func show() {
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }
}

/// Has no buttons. Closes by Escape, by Cmd+W and when it stops being the key window, so by a click anywhere else.
///
/// Not a scene of SwiftUI and never the main window: it shows nothing from the vault, so it needs no cover, and the
/// system does not restore it.
class AboutWindow: NSWindow {
    init(info: AboutInfo) {
        super.init(
            contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        // Also above the vault in full screen.
        collectionBehavior = .fullScreenAuxiliary
        // For VoiceOver only.
        title = String(localized: .about("About SealedSeal"))
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = NSColor(Theme.Colors.sealBackground)
        for button in [ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        let host = NSHostingView(rootView: AboutView(info: info) { [weak self] in self?.dismiss() })
        // The content continues under the title bar, which is empty.
        host.safeAreaRegions = []
        contentView = host
        setContentSize(host.fittingSize)
    }

    override var canBecomeMain: Bool { false }

    /// Not `close()`, after which the system could take the window for the last one and quit the app.
    private func dismiss() {
        orderOut(nil)
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    /// Unlike a panel, a window does not turn Escape into `cancelOperation` by itself.
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\u{1B}" { cancelOperation(nil) } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss()
    }

    /// The item Close in the menu. The system would refuse it for a window without a close button.
    override func performClose(_ sender: Any?) {
        dismiss()
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(performClose) || super.validateMenuItem(menuItem)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(performClose) || super.validateUserInterfaceItem(item)
    }

    override func accessibilityPerformCancel() -> Bool {
        dismiss()
        return true
    }
}
#endif
