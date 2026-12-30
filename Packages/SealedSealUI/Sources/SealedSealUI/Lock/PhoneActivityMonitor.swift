#if os(iOS)
import GameController
import SwiftUI
import UIKit.UIGestureRecognizerSubclass

/// Reports every sign that somebody uses the app: touches, scrolling and a pointer in all windows, typing, the hardware
/// keyboard and VoiceOver. It only finds out that something happened and never keeps what it was.
@MainActor
final class PhoneActivityMonitor {
    private let onActivity: () -> Void
    private var observers: [any NSObjectProtocol] = []

    init(onActivity: @escaping () -> Void) {
        self.onActivity = onActivity
    }

    /// Call it before the first window appears.
    func start() {
        guard observers.isEmpty else { return }
        observe(UIWindow.didBecomeVisibleNotification) { monitor, notification in
            if let window = notification.object as? UIWindow { monitor.watch(window) }
        }
        // The keyboard on the screen does not belong to the windows of the app.
        for name in [UITextField.textDidChangeNotification, UITextView.textDidChangeNotification] {
            observe(name) { monitor, _ in monitor.onActivity() }
        }
        // VoiceOver handles the touches itself. Switch Control is left out, because it moves the focus without the user.
        observe(UIAccessibility.elementFocusedNotification) { monitor, notification in
            let technology = notification.userInfo?[UIAccessibility.assistiveTechnologyUserInfoKey] as? String
            if technology == UIAccessibility.AssistiveTechnologyIdentifier.notificationVoiceOver.rawValue {
                monitor.onActivity()
            }
        }
        observe(.GCKeyboardDidConnect) { monitor, _ in monitor.watchKeyboard() }
        watchKeyboard()
    }

    private func observe(
        _ name: Notification.Name, _ action: @escaping @MainActor (PhoneActivityMonitor, Notification) -> Void
    ) {
        observers.append(
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] in
                // The main queue runs on the main actor, so the notification does not leave it.
                nonisolated(unsafe) let notification = $0
                MainActor.assumeIsolated {
                    if let self { action(self, notification) }
                }
            })
    }

    /// Sheets, alerts and the views of the app lie in a window, so its recognizers see their touches too.
    private func watch(_ window: UIWindow) {
        guard !(window.gestureRecognizers ?? []).contains(where: { $0 is TouchObserver }) else { return }
        let touches = TouchObserver(target: nil, action: nil)
        touches.onActivity = onActivity
        window.addGestureRecognizer(touches)
        // Scrolling with a trackpad or a mouse and moving the pointer send no touches.
        let scrolling = ScrollObserver(target: self, action: #selector(pointerUsed))
        scrolling.allowedScrollTypesMask = .all
        scrolling.allowedTouchTypes = []
        scrolling.cancelsTouchesInView = false
        window.addGestureRecognizer(scrolling)
        window.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(pointerUsed)))
    }

    @objc private func pointerUsed() { onActivity() }

    /// All connected keyboards are one object. Keys also arrive when no field has the focus.
    private func watchKeyboard() {
        guard let keyboard = GCKeyboard.coalesced else { return }
        keyboard.handlerQueue = .main
        keyboard.keyboardInput?.keyChangedHandler = { [weak self] _, _, _, _ in
            MainActor.assumeIsolated { self?.onActivity() }
        }
    }
}

/// Sees all touches of a window and never recognizes anything, so it changes nothing for the other recognizers.
private final class TouchObserver: UIGestureRecognizer {
    var onActivity: () -> Void = {}

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { onActivity() }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { onActivity() }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(event) }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    /// After a failure it gets no touches until all fingers are lifted.
    private func finish(_ event: UIEvent) {
        onActivity()
        let remaining = event.touches(for: self) ?? []
        if remaining.allSatisfy({ $0.phase == .ended || $0.phase == .cancelled }) { state = .failed }
    }
}

/// Recognizes scrolling next to the view that really scrolls.
private final class ScrollObserver: UIPanGestureRecognizer {
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
#endif
