#if os(macOS)
import AppKit
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Time that moves only when the test says so.
@MainActor private final class ManualClock {
    private var now = Duration.zero
    private var sleepers: [(end: Duration, continuation: CheckedContinuation<Void, Never>)] = []
    var sleeperCount: Int { sleepers.count }

    func sleep(for duration: Duration) async {
        await withCheckedContinuation { sleepers.append((now + duration, $0)) }
    }

    func advance(by duration: Duration) {
        now += duration
        let woken = sleepers.filter { $0.end <= now }
        sleepers.removeAll { $0.end <= now }
        for sleeper in woken { sleeper.continuation.resume() }
    }
}

/// Uses a pasteboard with a unique name, never the general one of the Mac the tests run on.
@MainActor @Suite final class RecoveryKeyClipboardTests {
    private struct WrongScreen: Error {}

    private let pasteboard = NSPasteboard.withUniqueName()
    private let center = NotificationCenter()
    private let clock = ManualClock()
    private let clipboard: RecoveryKeyClipboard
    private let key: RecoveryKeyCode

    init() throws {
        key = try #require(RecoveryKeyCode(rawBytes: Data(0..<32)))
        clipboard = RecoveryKeyClipboard(
            pasteboard: pasteboard, center: center, sleep: { [clock] in await clock.sleep(for: $0) })
    }

    isolated deinit { pasteboard.releaseGlobally() }

    private var text: String? { pasteboard.string(forType: .string) }

    /// Lets the tasks of the app run until the condition holds; it must not depend on the time.
    private func wait(until condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
        #expect(condition())
    }

    private func quit() { center.post(name: NSApplication.willTerminateNotification, object: nil) }

    @Test func copiesShownKeyWithMark() async throws {
        #expect(clipboard.copy(key))
        #expect(text == key.groups.joined(separator: "-"))
        #expect(pasteboard.pasteboardItems?.count == 1)
        let types = try #require(pasteboard.types)
        #expect(types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")))
        await wait { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(60))
        await wait { text == nil }
    }

    @Test func removesKeyAfterMinute() async {
        clipboard.copy(key)
        await wait { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(59))
        #expect(clock.sleeperCount == 1 && text == key.text)
        clock.advance(by: .seconds(1))
        await wait { text == nil }
        #expect(pasteboard.pasteboardItems?.isEmpty != false)
    }

    @Test func secondCopyGetsWholeMinute() async {
        clipboard.copy(key)
        await wait { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(40))
        clipboard.copy(key)
        await wait { clock.sleeperCount == 2 }
        clock.advance(by: .seconds(20))
        for _ in 0..<100 { await Task.yield() }
        #expect(text == key.text)
        clock.advance(by: .seconds(40))
        await wait { text == nil }
    }

    @Test func keepsNewerContentOfAnotherApp() async {
        clipboard.copy(key)
        await wait { clock.sleeperCount == 1 }
        pasteboard.clearContents()
        pasteboard.setString("Something else", forType: .string)
        clock.advance(by: .seconds(60))
        for _ in 0..<100 { await Task.yield() }
        #expect(text == "Something else")
        quit()
        #expect(text == "Something else")
    }

    @Test func removesKeyAtQuit() async {
        quit()
        clipboard.copy(key)
        await wait { clock.sleeperCount == 1 }
        quit()
        #expect(text == nil)
        clock.advance(by: .seconds(60))
    }

    @Test func messageDisappears() async {
        let model = RecoveryKeyModel(key: key, clipboard: clipboard) {}
        #expect(!model.isCopied)
        model.copy()
        #expect(model.isCopied && text == key.text)
        // The removal and the message.
        await wait { clock.sleeperCount == 2 }
        clock.advance(by: RecoveryKeyModel.messageDuration)
        await wait { !model.isCopied }
        #expect(text == key.text)
        clock.advance(by: .seconds(60))
        await wait { text == nil }
    }

    /// The whole way: a new vault, a lock and a confirmation before the minute is over, and the copy opens the vault.
    @Test func copiedKeyOfNewVaultUnlocks() async throws {
        let model = AppModel(service: InMemoryVaultService(), sharingSource: SharingStub(), clipboard: clipboard)
        await model.start()
        guard case .setup(let setup) = model.phase else { throw WrongScreen() }
        setup.newPassword.password = "correct horse battery"
        setup.newPassword.confirmation = "correct horse battery"
        await setup.submit()
        guard case .recoveryKey(let shown) = model.phase else { throw WrongScreen() }
        shown.copy()
        await wait { clock.sleeperCount == 2 }
        await model.lock()
        shown.isWrittenDown = true
        shown.confirm()
        #expect(text == shown.key.text)

        guard case .locked(let unlock) = model.phase else { throw WrongScreen() }
        unlock.forgotPassword()
        guard case .recovery(let recovery) = model.phase else { throw WrongScreen() }
        recovery.keyText = try #require(text)
        recovery.newPassword.password = "another long password"
        recovery.newPassword.confirmation = "another long password"
        await recovery.submit()
        guard case .unlocked = model.phase else { throw WrongScreen() }

        clock.advance(by: .seconds(60))
        await wait { text == nil }
    }

    /// In the settings, and the window is closed and everything about the app is gone before the minute is over.
    @Test func replacedKeyIsRemovedAfterLockAndClosedWindow() async throws {
        let password = "correct horse battery"
        var model: AppModel? = AppModel(
            service: InMemoryVaultService(password: password), sharingSource: SharingStub(),
            clipboard: RecoveryKeyClipboard(
                pasteboard: pasteboard, center: center, sleep: { [clock] in await clock.sleep(for: $0) }))
        await model?.start()
        guard case .locked(let unlock) = model?.phase else { throw WrongScreen() }
        unlock.password = password
        await unlock.submit()
        model?.keys.startRecoveryKeyRequest()
        guard case .recoveryKeyRequest(let form) = model?.keys.screen else { throw WrongScreen() }
        form.password = password
        await form.submit()
        guard case .recoveryKey(let shown) = model?.keys.screen else { throw WrongScreen() }
        shown.copy()
        await wait { clock.sleeperCount == 2 }
        #expect(text == shown.key.text)

        await model?.lock()
        model?.keys.cancel()
        model = nil
        clock.advance(by: .seconds(60))
        await wait { text == nil }
    }
}
#endif
