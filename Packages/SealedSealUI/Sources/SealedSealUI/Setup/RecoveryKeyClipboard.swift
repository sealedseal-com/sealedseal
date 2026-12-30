#if os(macOS)
import AppKit
#else
import UIKit
import UniformTypeIdentifiers
#endif

/// Puts a new recovery key on the clipboard for a minute, for example for a password manager.
///
/// The owner's only exception from the rule that no key reaches the clipboard (specification, section 3). The copy
/// stays on this device and is removed after `lifetime`. It is not protected from another app that reads the clipboard
/// during that time, nor from a clipboard manager that ignores the mark of a secret.
@MainActor
final class RecoveryKeyClipboard: NSObject {
    typealias Sleep = @MainActor (Duration) async -> Void

    static let lifetime = Duration.seconds(60)

    /// Waits also while the device sleeps.
    static let systemSleep: Sleep = { try? await Task.sleep(for: $0, clock: .continuous) }

    let sleep: Sleep

    #if os(macOS)
    /// See nspasteboard.org. Clipboard managers that respect it do not store the content.
    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let pasteboard: NSPasteboard
    /// The `changeCount` of the last copy, until it is removed.
    private var lastCopy: Int?

    init(
        pasteboard: NSPasteboard = .general, center: NotificationCenter = .default,
        sleep: @escaping Sleep = RecoveryKeyClipboard.systemSleep
    ) {
        self.pasteboard = pasteboard
        self.sleep = sleep
        super.init()
        center.addObserver(
            self, selector: #selector(appWillQuit), name: NSApplication.willTerminateNotification, object: nil)
    }

    /// Returns whether the key is on the clipboard.
    @discardableResult func copy(_ key: RecoveryKeyCode) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(key.text, forType: .string), item.setString("", forType: Self.concealed) else {
            return false
        }
        let copy = pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.writeObjects([item]) else { return false }
        lastCopy = copy
        // Keeps this object alive and nothing cancels it, neither a lock nor a closed window.
        Task {
            // Otherwise the system may delay the timer of an app that is not visible, or end the app without a notice.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting to clear the clipboard")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            await sleep(Self.lifetime)
            remove(copy)
        }
        return true
    }

    /// Leaves anything that was copied later, by this app or another one.
    private func remove(_ copy: Int) {
        if pasteboard.changeCount == copy { pasteboard.clearContents() }
        if lastCopy == copy { lastCopy = nil }
    }

    @objc private func appWillQuit() {
        if let lastCopy { remove(lastCopy) }
    }
    #else
    init(sleep: @escaping Sleep = RecoveryKeyClipboard.systemSleep) {
        self.sleep = sleep
    }

    /// The system removes the key by itself, also when the app no longer runs. Returns whether the key was copied.
    @discardableResult func copy(_ key: RecoveryKeyCode) -> Bool {
        let expiration = Date.now.addingTimeInterval(TimeInterval(Self.lifetime.components.seconds))
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: key.text]], options: [.localOnly: true, .expirationDate: expiration])
        return true
    }
    #endif
}
