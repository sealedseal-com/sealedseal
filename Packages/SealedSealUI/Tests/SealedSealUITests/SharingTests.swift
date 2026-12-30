import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

#if os(macOS)
import AppKit
import CoreAudio
import SwiftUI
#endif

@MainActor @Suite struct SharingTests {
    private struct WrongPhase: Error {}

    private let password = "correct horse battery"
    private let sharing = SharingStub()

    private func startedModel(_ service: any VaultService) async -> AppModel {
        let model = AppModel(service: service, sharingSource: sharing)
        await model.start()
        return model
    }

    private func unlockedModel(_ service: any VaultService) async throws -> AppModel {
        let model = await startedModel(service)
        try await unlock(model)
        #expect(isUnlocked(model))
        return model
    }

    private func unlockModel(_ model: AppModel) throws -> UnlockModel {
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        return unlock
    }

    private func unlock(_ model: AppModel) async throws {
        let unlock = try unlockModel(model)
        unlock.password = password
        await unlock.submit()
    }

    private func isUnlocked(_ model: AppModel) -> Bool {
        if case .unlocked = model.phase { true } else { false }
    }

    // MARK: Verdicts

    @Test func audioVerdictFollowsTable() {
        func verdict(_ kinds: AudioOutput.Kind...) -> SharingVerdict {
            SharingVerdict(outputs: kinds.map { AudioOutput(kind: $0) })
        }
        for kind in AudioOutput.Kind.allCases {
            switch kind {
            case .airPlay: #expect(verdict(kind) == .shared(target: nil))
            case .builtIn, .wiredHeadphones, .bluetooth: #expect(verdict(kind) == .notShared)
            case .other: #expect(verdict(kind) == .unclear)
            }
        }
        #expect(verdict() == .unclear)
        #expect(verdict(.builtIn, .other) == .unclear)
        #expect(verdict(.builtIn, .bluetooth) == .notShared)
        #expect(verdict(.other, .airPlay) == .shared(target: nil))
        let outputs = [AudioOutput(kind: .builtIn, name: "Speaker"), AudioOutput(kind: .airPlay, name: "Kitchen")]
        #expect(SharingVerdict(outputs: outputs) == .shared(target: "Kitchen"))
    }

    @Test func screenVerdictFollowsTable() {
        #expect(SharingVerdict(captures: [false, true]) == .shared(target: nil))
        #expect(SharingVerdict(captures: [nil, true]) == .shared(target: nil))
        #expect(SharingVerdict(captures: [false, false]) == .notShared)
        #expect(SharingVerdict(captures: [false, nil]) == .unclear)
        #expect(SharingVerdict(captures: []) == .unclear)
    }

    #if os(macOS)
    @Test func transportTypesOfMacFollowTable() {
        let kinds: [(UInt32, AudioOutput.Kind)] = [
            (kAudioDeviceTransportTypeAirPlay, .airPlay), (kAudioDeviceTransportTypeBuiltIn, .builtIn),
            (kAudioDeviceTransportTypeBluetooth, .bluetooth), (kAudioDeviceTransportTypeBluetoothLE, .bluetooth),
            (kAudioDeviceTransportTypeHDMI, .other), (kAudioDeviceTransportTypeDisplayPort, .other),
            (kAudioDeviceTransportTypeUSB, .other), (kAudioDeviceTransportTypeVirtual, .other),
            (kAudioDeviceTransportTypeAggregate, .other), (kAudioDeviceTransportTypeUnknown, .other),
        ]
        for (type, kind) in kinds { #expect(AudioOutput.Kind(transportType: type) == kind, "\(type)") }
    }

    private final class Calls { var count = 0 }

    @Test func macReportsActivationAndDisplays() {
        let center = NotificationCenter()
        let calls = Calls()
        let source = MacSharingSource(appCenter: center)
        source.observe { calls.count += 1 }
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(calls.count == 1)
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(calls.count == 2)
    }
    #endif

    // MARK: Before unlocking

    nonisolated static let shared: [(SharingVerdict, SharingVerdict)] = [
        (.shared(target: nil), .notShared), (.notShared, .shared(target: "Kitchen")),
        (.unclear, .shared(target: nil)), (.shared(target: nil), .unclear),
    ]

    /// Also when the notification did not come: the state is read before unlocking.
    @Test(arguments: shared, [true, false])
    func sharingBlocksUnlocking(_ verdicts: (SharingVerdict, SharingVerdict), isNoticed: Bool) async throws {
        let service = InMemoryVaultService(password: password)
        let model = await startedModel(service)
        sharing.set(screen: verdicts.0, audio: verdicts.1, isNoticed: isNoticed)
        try await unlock(model)
        #expect(!isUnlocked(model))
        #expect(model.sharing.isSharing)
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }

        sharing.set()
        #expect(!model.sharing.isSharing)
        // Nothing unlocks by itself.
        #expect(try unlockModel(model).password.isEmpty)
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
        try await unlock(model)
        #expect(isUnlocked(model))
    }

    @Test func sharingBeforeStartIsNoticed() async throws {
        sharing.set(screen: .shared(target: nil))
        let model = await startedModel(InMemoryVaultService(password: password))
        #expect(model.sharing.isSharing)
        try await unlock(model)
        #expect(!isUnlocked(model))
    }

    @Test func sharingBlocksRecoveryKey() async throws {
        let service = InMemoryVaultService(password: password)
        let model = await startedModel(service)
        sharing.set(audio: .shared(target: nil))
        try unlockModel(model).forgotPassword()
        guard case .recovery(let recovery) = model.phase else { throw WrongPhase() }
        recovery.keyText = try #require(await service.currentRecoveryKey()).text
        recovery.newPassword.password = "another long password"
        recovery.newPassword.confirmation = "another long password"
        await recovery.submit()
        #expect(!isUnlocked(model))
        #expect(recovery.failure == .vault(.sharing))
        // The password was not changed either.
        try await service.unlock(password: password)
    }

    @Test(arguments: [true, false]) func sharingBlocksCreation(isNoticed: Bool) async throws {
        let service = InMemoryVaultService()
        let model = await startedModel(service)
        sharing.set(screen: .shared(target: nil), isNoticed: isNoticed)
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        await setup.submit()
        #expect(setup.error == .sharing)
        #expect(try await !service.vaultExists())
        guard case .setup = model.phase else { throw WrongPhase() }
    }

    @Test func unclearBlocksNothing() async throws {
        sharing.set(screen: .unclear, audio: .unclear)
        let model = try await unlockedModel(InMemoryVaultService(password: password))
        #expect(!model.sharing.isSharing)
    }

    // MARK: During unlocking

    @Test(arguments: [true, false], [true, false])
    func sharingDuringUnlockingWins(isNoticed: Bool, endsBefore: Bool) async throws {
        // A sharing that nobody noticed and that is over cannot be found.
        guard isNoticed || !endsBefore else { return }
        let vault = InMemoryVaultService(password: password)
        let service = SlowVaultService(vault)
        let model = await startedModel(service)
        let unlock = try unlockModel(model)
        unlock.password = password
        let submitting = Task { await unlock.submit() }
        await service.waitUntilStarted()
        sharing.set(screen: .shared(target: nil), isNoticed: isNoticed)
        if endsBefore { sharing.set() }
        await service.finish()
        await submitting.value
        #expect(!isUnlocked(model))
        await #expect(throws: VaultError.locked) { try await vault.children(of: nil) }
    }

    // MARK: While unlocked

    @Test(arguments: shared)
    func sharingLocksAtOnce(_ verdicts: (SharingVerdict, SharingVerdict)) async throws {
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        sharing.set(screen: verdicts.0, audio: verdicts.1)
        #expect(!isUnlocked(model))
        #expect(model.sharing.isSharing)
        sharing.set()
        #expect(!isUnlocked(model))
        try await unlock(model)
        #expect(isUnlocked(model))
    }

    #if os(macOS)
    /// The made-up video has no sound.
    @Test func sharingStopsPlayback() async throws {
        let service = InMemoryVaultService(password: password, chunkSize: 1 << 20)
        let model = try await unlockedModel(service)
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        let file = try await service.addFile(named: "a.mov", content: try await VideoViewerTests.video.value)
        await browser.reload()
        await browser.open(file.id)
        let viewer = try #require(model.viewer)
        await viewer.load()
        guard case .video(let video) = viewer.content else { throw WrongPhase() }
        for _ in 0..<2000 where !video.isReady { try await Task.sleep(for: .milliseconds(10)) }
        video.togglePlayback()
        for _ in 0..<2000 where !video.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        #expect(video.isPlaying)

        sharing.set(audio: .shared(target: "Kitchen"))
        #expect(!video.isPlaying && video.player.rate == 0 && video.player.currentItem == nil)
        #expect(model.viewer == nil)
        #expect(!isUnlocked(model))
        #expect(model.sharing.audio == .shared(target: "Kitchen"))
    }
    #endif

    // MARK: New recovery key

    @Test(arguments: [true, false]) func newKeySurvivesSharingDuringSetup(isNoticed: Bool) async throws {
        let vault = InMemoryVaultService()
        let service = SlowVaultService(vault)
        let model = await startedModel(service)
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        let submitting = Task { await setup.submit() }
        await service.waitUntilStarted()
        sharing.set(screen: .shared(target: nil), isNoticed: isNoticed)
        await service.finish()
        await submitting.value
        // The warning covers the key, see `RootView`.
        #expect(model.sharing.isSharing && model.hasUnconfirmedRecoveryKey)
        await #expect(throws: VaultError.locked) { try await vault.children(of: nil) }

        sharing.set()
        guard case .recoveryKey(let recoveryKey) = model.phase else { throw WrongPhase() }
        #expect(await vault.currentRecoveryKey() == recoveryKey.key)
        recoveryKey.isWrittenDown = true
        recoveryKey.confirm()
        _ = try unlockModel(model)
        #expect(!model.hasUnconfirmedRecoveryKey)
    }

    /// The vault is open since its creation, so the confirmation is the last chance to notice.
    @Test func confirmingKeyReadsStateAgain() async throws {
        let service = InMemoryVaultService()
        let model = await startedModel(service)
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        await setup.submit()
        guard case .recoveryKey(let recoveryKey) = model.phase else { throw WrongPhase() }
        sharing.set(screen: .shared(target: nil), isNoticed: false)
        recoveryKey.isWrittenDown = true
        recoveryKey.confirm()
        _ = try unlockModel(model)
        #expect(model.sharing.isSharing)
    }

    @Test func replacedKeySurvivesSharing() async throws {
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        model.keys.startRecoveryKeyRequest()
        guard case .recoveryKeyRequest(let form) = model.keys.screen else { throw WrongPhase() }
        form.password = password
        await form.submit()
        sharing.set(screen: .shared(target: nil))
        #expect(!isUnlocked(model) && model.hasUnconfirmedRecoveryKey)
        sharing.set()
        guard case .recoveryKey(let recoveryKey) = model.keys.screen else { throw WrongPhase() }
        #expect(await service.currentRecoveryKey() == recoveryKey.key)
    }
}

#if os(macOS)
/// Images of the warning for a visual check; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct SharingRenderings {
    private func render(_ view: some View, named name: String) async throws {
        try await OffscreenRenderer.render(view, named: "\(name)-wide")
        let narrow = view.environment(\.isTouch, true).environment(\.horizontalSizeClass, .compact)
        try await OffscreenRenderer.render(narrow, named: "\(name)-narrow", size: CGSize(width: 300, height: 640))
        try await OffscreenRenderer.render(
            narrow.environment(\.dynamicTypeSize, .accessibility5), named: "\(name)-large-text",
            size: CGSize(width: 130, height: 640))
    }

    @Test func warnings() async throws {
        let sharing = SharingStub()
        let model = AppModel(service: InMemoryVaultService(), sharingSource: sharing)
        await model.start()
        let view = RootView(model: model)
        sharing.set(screen: .shared(target: nil))
        try await render(view, named: "sharing-1-screen")
        sharing.set(audio: .shared(target: "Made-up Living Room Speaker"))
        try await render(view, named: "sharing-2-audio")
        sharing.set()
        guard case .setup(let setup) = model.phase else { return }
        setup.newPassword.password = "made up password"
        setup.newPassword.confirmation = "made up password"
        await setup.submit()
        sharing.set(screen: .shared(target: nil), audio: .shared(target: "Made-up Living Room Speaker"))
        try await render(view, named: "sharing-3-both-with-key")
    }

    @Test func settingsHideNewKey() async throws {
        let sharing = SharingStub()
        let model = AppModel(service: InMemoryVaultService(password: "made up password"), sharingSource: sharing)
        await model.start()
        guard case .locked(let unlock) = model.phase else { return }
        unlock.password = "made up password"
        await unlock.submit()
        model.keys.startRecoveryKeyRequest()
        guard case .recoveryKeyRequest(let form) = model.keys.screen else { return }
        form.password = "made up password"
        await form.submit()
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let defaults = try #require(UserDefaults(suiteName: name))
        let view = SettingsView(model: model, autoLock: AutoLock(defaults: defaults, onExpire: {}))
        let size = CGSize(width: 460, height: 640)
        try await OffscreenRenderer.render(view, named: "sharing-4-settings-key", size: size)
        sharing.set(screen: .shared(target: nil))
        try await OffscreenRenderer.render(view, named: "sharing-5-settings-hidden", size: size)
    }
}
#endif
