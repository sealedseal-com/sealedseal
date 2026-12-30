import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

#if os(macOS)
import AppKit
import SwiftUI
#endif

/// Which form the locked screen shows, and what it looks like.
@MainActor @Suite(.timeLimit(.minutes(1))) struct LockedScreenTests {
    private struct WrongScreen: Error {}

    private let password = "made-up password"
    private let service = InMemoryVaultService(password: "made-up password")

    private func setBiometrics(
        _ method: BiometricMethod? = .touchID, isReady: Bool = true, key: BiometricStatus.Key = .on
    ) async {
        await service.setBiometrics(BiometricStatus(method: method, isReady: isReady, key: key))
    }

    /// The locked screen after the first prompt was cancelled, or without one when nothing can be asked for.
    private func lockedModel(cancelled: Bool = true) async throws -> AppModel {
        if cancelled { await service.setFailure(.biometricsCancelled, for: .biometrics) }
        let model = AppModel(service: service)
        await model.start()
        let unlock = try unlockModel(model)
        try await wait { unlock.form != .unknown && !unlock.isWorking }
        if cancelled { try await wait { await service.promptCount == 1 && !unlock.isWorking } }
        return model
    }

    private func unlockModel(_ model: AppModel) throws -> UnlockModel {
        guard case .locked(let unlock) = model.phase else { throw WrongScreen() }
        return unlock
    }

    private func wait(until isDone: () async -> Bool) async throws {
        for _ in 0..<1000 where await !isDone() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await isDone())
    }

    // MARK: Forms

    @Test func nothingIsOfferedUntilBiometricsAreKnown() async {
        let gate = VaultGate(service: service) { false }
        let unlock = UnlockModel(gate: gate, onUnlock: {}, onForgottenPassword: {})
        #expect(unlock.form == .unknown)
        await unlock.refreshBiometrics()
        #expect(unlock.form == .password(alternative: nil))
    }

    @Test(arguments: [BiometricMethod.touchID, .faceID])
    func biometricsComeFirstAlsoAfterCancel(method: BiometricMethod) async throws {
        await setBiometrics(method)
        let unlock = try unlockModel(try await lockedModel())
        #expect(unlock.form == .biometrics(method))
        #expect(unlock.error == nil)
    }

    @Test func linksSwitchFormsAndLinkBackOpensOnePrompt() async throws {
        await setBiometrics()
        let model = try await lockedModel()
        let unlock = try unlockModel(model)
        unlock.choosePassword()
        #expect(unlock.form == .password(alternative: .touchID))
        unlock.password = "wrong"
        await unlock.submit()
        #expect(unlock.error == .wrongPassword && unlock.form == .password(alternative: .touchID))
        unlock.password = "half typed"
        #expect(await service.promptCount == 1)
        await service.holdPrompts()
        let choosing = Task { await unlock.chooseBiometrics() }
        try await wait { await service.promptCount == 2 }
        #expect(unlock.form == .biometrics(.touchID) && unlock.isWorking)
        #expect(unlock.password.isEmpty && unlock.error == nil)
        // A double click, and the events that come with the prompt.
        await unlock.chooseBiometrics()
        await model.userDidReturn()?.value
        #expect(await service.promptCount == 2)
        await service.answerPrompts()
        await choosing.value

        // Cancelled, so only the button or the link asks again.
        #expect(unlock.form == .biometrics(.touchID) && unlock.error == nil && !unlock.isWorking)
        model.registerActivity()
        await model.userDidReturn()?.value
        #expect(await service.promptCount == 2)
        unlock.choosePassword()
        await service.setFailure(nil, for: .biometrics)
        await unlock.chooseBiometrics()
        #expect(await service.promptCount == 3)
        guard case .unlocked = model.phase else { throw WrongScreen() }
    }

    @Test func everyLockStartsWithBiometrics() async throws {
        await setBiometrics()
        let model = try await lockedModel()
        let unlock = try unlockModel(model)
        unlock.choosePassword()
        unlock.password = password
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw WrongScreen() }
        browser.lock()
        let next = try unlockModel(model)
        try await wait { next.form == .biometrics(.touchID) }
        next.choosePassword()
        await model.lock()
        let last = try unlockModel(model)
        try await wait { last.form == .biometrics(.touchID) }
    }

    @Test(arguments: [
        BiometricStatus.unavailable, BiometricStatus(method: .touchID, isReady: true, key: .off),
        BiometricStatus(method: .touchID, isReady: false, key: .on),
        BiometricStatus(method: .faceID, isReady: true, key: .lost(.enrollmentChanged)),
    ])
    func passwordIsShownAtOnceWithoutWayBack(status: BiometricStatus) async throws {
        await service.setBiometrics(status)
        let unlock = try unlockModel(try await lockedModel(cancelled: false))
        #expect(unlock.form == .password(alternative: nil))
        #expect(await service.promptCount == 0)
    }

    @Test func failedAttemptStaysAndLockoutShowsPasswordWithReason() async throws {
        await setBiometrics()
        let unlock = try unlockModel(try await lockedModel())
        await service.setFailure(.biometricsNotRecognized, for: .biometrics)
        await unlock.unlockWithBiometrics()
        #expect(unlock.form == .biometrics(.touchID) && unlock.error == .biometricsNotRecognized)
        // The system allows no more attempts.
        await service.holdPrompts()
        let attempt = Task { await unlock.unlockWithBiometrics() }
        try await wait { await service.promptCount == 3 }
        await setBiometrics(isReady: false)
        await service.answerPrompts()
        await attempt.value
        #expect(unlock.form == .password(alternative: nil) && unlock.error == .biometricsNotRecognized)
    }

    /// For example when the lid of a Mac is opened: the typed text must not disappear.
    @Test(arguments: [true, false]) func typedPasswordStaysWhenBiometricsBecomeUsable(isTyped: Bool) async throws {
        await setBiometrics(isReady: false)
        let unlock = try unlockModel(try await lockedModel(cancelled: false))
        if isTyped { unlock.password = "half typed" }
        await setBiometrics()
        await unlock.refreshBiometrics()
        #expect(unlock.form == (isTyped ? .password(alternative: .touchID) : .biometrics(.touchID)))
        #expect(unlock.password == (isTyped ? "half typed" : ""))
    }

    // MARK: View

    #if os(macOS)
    /// The approved picture is kept in the brand assets too.
    @Test func pictureIsApprovedOne() throws {
        let tests = URL(filePath: #filePath).deletingLastPathComponent()
        let asset = "../../Sources/SealedSealUI/Resources/Images.xcassets/LockSeal.imageset/lock-seal.svg"
        let used = try Data(contentsOf: tests.appending(path: asset).standardized)
        let source = tests.appending(path: "../../../../assets/brand/lock-seal.svg").standardized
        #expect(try used == Data(contentsOf: source))
    }

    private static func field(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    /// The window is never shown.
    @Test func passwordFieldGetsFocus() async throws {
        await setBiometrics()
        let unlock = try unlockModel(try await lockedModel())
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 860, height: 720), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: UnlockView(model: unlock))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(Self.field(in: host) == nil)

        unlock.choosePassword()
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host)?.currentEditor() != nil
        }
        // The field is disabled during the work, which takes the focus away.
        unlock.password = "wrong"
        await unlock.submit()
        #expect(unlock.error == .wrongPassword)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host)?.currentEditor() != nil
        }

        // A lockout shows the field while the work still runs.
        await service.setFailure(.biometricsNotRecognized, for: .biometrics)
        await service.holdPrompts()
        let attempt = Task { await unlock.chooseBiometrics() }
        try await wait { await service.promptCount == 2 }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host) == nil
        }
        await setBiometrics(isReady: false)
        await service.answerPrompts()
        await attempt.value
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host)?.currentEditor() != nil
        }
    }

    /// The picture is the first thing to give way, and only as much as needed.
    @Test func pictureShrinksInLowWindow() {
        let rest: CGFloat = 300
        func side(_ available: CGFloat, width: CGFloat? = 400) -> CGFloat {
            PictureColumn(availableHeight: available).pictureSide(width: width, rest: rest)
        }
        #expect(side(1000) == 150)
        #expect(side(466) == 150)
        #expect(side(400) == 84)
        #expect(side(200) == 48)
        #expect(side(1000, width: 100) == 100)
    }

    /// See `OffscreenRenderer` and `TouchRenderings`.
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func pictures() async throws {
        await setBiometrics()
        let model = try await lockedModel()
        let unlock = try unlockModel(model)
        try await render(model, "1-touch-id")
        unlock.choosePassword()
        try await render(model, "2-password")
        await service.setFailure(.biometricsNotRecognized, for: .biometrics)
        await unlock.chooseBiometrics()
        try await render(model, "3-not-recognized")
        await service.setFailure(.biometricKeyLost(.enrollmentChanged), for: .biometrics)
        await unlock.unlockWithBiometrics()
        try await render(model, "4-lost")
        await setBiometrics(.faceID)
        await unlock.refreshBiometrics()
        try await render(model, "5-face-id")
    }

    private func render(_ model: AppModel, _ name: String) async throws {
        let sizes = [
            ("mac", 860.0, 720.0), ("low", 860, 420), ("narrow", 300, 640), ("large-text", 130, 640),
            ("keyboard", 300, 330),
        ]
        for (kind, width, height) in sizes {
            let isTouch = kind != "mac" && kind != "low"
            let view = RootView(model: model).environment(\.isTouch, isTouch).environment(\.isNarrow, isTouch)
                .environment(\.dynamicTypeSize, kind == "large-text" ? .accessibility5 : .large)
            try await OffscreenRenderer.render(
                view, named: "lock-\(name)-\(kind)", size: CGSize(width: width, height: height))
        }
    }
    #endif
}
