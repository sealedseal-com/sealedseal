import Foundation
import Observation
import SealedSealCore

/// Which screen the app shows. It owns the models of the screens before unlocking.
@MainActor @Observable
public final class AppModel {
    public enum Phase {
        case loading
        /// It is not known whether a vault exists. Setup must not be offered then.
        case failed(VaultError)
        case setup(SetupModel)
        /// There is no vault on this device and iCloud could not be asked.
        case cloudUnknown
        case join(JoinModel)
        case joinRecovery(RecoveryModel)
        case recoveryKey(RecoveryKeyModel)
        case locked(UnlockModel)
        case recovery(RecoveryModel)
        case unlocked(VaultBrowser)
    }

    public private(set) var phase = Phase.loading
    @ObservationIgnored private var isStarting = false
    /// The open file; it covers the main window of the unlocked vault.
    public private(set) var viewer: ViewerModel?
    /// Whether the settings of iPhone and iPad take the place of the main window. The Mac has a window for them.
    private(set) var isShowingSettings = false
    /// One for all folders and windows, kept also over a lock and the next start of the app.
    var itemLayout: MainWindowView.ItemLayout {
        didSet { itemLayout.store(in: defaults) }
    }
    /// Whether the content of the window is hidden because the app is not active. A video stops then and stays paused
    /// after the return.
    public internal(set) var isCovered = false {
        didSet {
            autoLock?.screen.isActive = !isCovered
            if case .unlocked(let browser) = phase { browser.isCovered = isCovered }
            if isCovered {
                viewer?.pause()
            } else if oldValue {
                userDidReturn()
                Task { await takeOverSharedFiles() }
            }
        }
    }
    /// Whether the locked screen may show the prompt for biometrics without a button: once after a start or a lock of
    /// an open vault, but not after a lock by hand.
    @ObservationIgnored private var mayAskByItself = true
    public let service: any VaultService
    /// The part of the settings about the password and the recovery key.
    public let keys: KeySettingsModel
    let sync: SyncModel
    /// Used only on iPhone and iPad.
    let shareOut: ShareOut
    /// Locks after inactivity; the app sets it when it starts. Call its `registerActivity` for a use of the app that is
    /// not an event of the system.
    public var autoLock: AutoLock? {
        didSet {
            autoLock?.screen.isActive = !isCovered
            observeVideo()
        }
    }
    @ObservationIgnored private var videoObserver: Task<Void, Never>?

    /// Lets an import finish in the background. Only iPhone and iPad set it, when the app starts.
    var backgroundImport: BackgroundImport?

    /// What holds off the lock in the background. Only the Mac has it, from `BackgroundLock`.
    @ObservationIgnored var backgroundHold: BackgroundHold?

    /// Files that were not imported before a lock, which ended the import or hid its result before the user confirmed
    /// it. Only the number, because names must not stay in memory while the vault is locked.
    @ObservationIgnored private(set) var unreportedFileCount = 0

    /// What the user already knows about shared files that wait. They stay where they are, so it would come up again with
    /// every return to the app.
    @ObservationIgnored private var reportedSharedFiles: [SharedFileProblem] = []

    let sharing: SharingGuard
    /// Tests give their own.
    @ObservationIgnored var makePlaybackSession: @MainActor () -> (any PlaybackSession)? = PlaybackSessions.system
    private let gate: VaultGate
    private let clipboard: RecoveryKeyClipboard
    @ObservationIgnored private let defaults: UserDefaults

    /// Create it before the first window, so that no change of the sharing is missed.
    public convenience init(service: any VaultService, sharingSource: any SharingSource) {
        self.init(service: service, sharingSource: sharingSource, clipboard: RecoveryKeyClipboard())
    }

    init(
        service: any VaultService, sharingSource: any SharingSource, clipboard: RecoveryKeyClipboard,
        copies: ReadableCopies = .standard, defaults: UserDefaults = .standard,
        pauseSync: (@Sendable (Duration) async -> Void)? = nil
    ) {
        self.service = service
        self.defaults = defaults
        itemLayout = MainWindowView.ItemLayout(from: defaults)
        self.clipboard = clipboard
        let sharing = SharingGuard(source: sharingSource)
        self.sharing = sharing
        gate = VaultGate(service: service) { sharing.refresh() }
        keys = KeySettingsModel(service: service, clipboard: clipboard)
        sync = SyncModel(service: service, sleep: pauseSync)
        shareOut = ShareOut(service: service, copies: copies)
        sync.onCatalogChange = { [weak self] in await self?.vaultDidChange() }
        sync.onContentMove = { [weak self] in
            if case .unlocked(let browser) = self?.phase { browser.contentDidMove() }
        }
        sync.onProgress = { [weak self] in await self?.contentDidMove() }
        sync.isImporting = { [weak self] in
            if case .unlocked(let browser) = self?.phase { browser.importProgress != nil } else { false }
        }
        shareOut.onLocked = { [weak self] in self?.beginLocking() }
        shareOut.onProgress = { [weak self] in
            guard let self else { return }
            autoLock?.workDidProgress(shareOut.isPreparing ? .sharingOut : nil)
        }
        shareOut.onPreparationEnd = { [weak self] in self?.autoLock?.screen.workDidEnd(.sharingOut) }
        gate.onPrompt = { [weak self] in self?.backgroundHold?.promptChanged(isOpen: $0) }
        sharing.start { [weak self] in self?.beginLocking() }
    }

    /// Finds out whether there is a vault, on this device or in iCloud. Called when the app starts and after a failure.
    public func start() async {
        switch phase {
        case .loading, .failed, .cloudUnknown: break
        default: return
        }
        // iCloud may take seconds, and another window may ask meanwhile.
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        phase = .loading
        do {
            if try await service.vaultExists() {
                showLocked()
                userDidReturn()
            } else {
                switch (try? await service.cloudVault()) ?? .unknown {
                case .none, .noAccount: showSetup()
                case .found: showJoin()
                case .unknown: phase = .cloudUnknown
                }
            }
        } catch {
            phase = .failed(VaultError(error))
        }
    }

    /// The choice of the user when iCloud could not be asked.
    func createVaultAnyway() {
        if case .cloudUnknown = phase { showSetup() }
    }

    public func lock() async {
        await beginLocking().value
    }

    /// Hides everything at once and wipes the keys outside the main actor; the task ends when they are wiped.
    ///
    /// Typed passwords and recovery keys are dropped too. Only a new recovery key stays on the screen until the user
    /// confirms it, because it cannot be shown again.
    @discardableResult
    public func beginLocking(isByHand: Bool = false) -> Task<Void, Never> {
        let locking = gate.lock()
        // Locking a locked vault again, for example in the background, must not allow another prompt.
        if case .unlocked = phase { mayAskByItself = !isByHand }
        keys.vaultDidLock()
        sync.vaultDidLock()
        shareOut.vaultDidLock()
        autoLock?.screen.endAll()
        backgroundHold?.endAll()
        isShowingSettings = false
        switch phase {
        case .unlocked(let browser):
            browser.close()
            showLocked()
        case .locked, .recovery: showLocked()
        // A running creation already has its own copy of the password.
        case .setup(let setup): setup.newPassword = NewPassword()
        case .join(let join): join.password = ""
        case .joinRecovery(let recovery): recovery.clear()
        case .recoveryKey, .loading, .failed, .cloudUnknown: break
        }
        return locking
    }

    /// Tells `autoLock` when a video plays.
    private func observeVideo() {
        videoObserver?.cancel()
        guard let autoLock else { return }
        let changes = Observations { [weak self] in self?.viewer?.isVideoRunning ?? false }
        videoObserver = Task { [weak autoLock] in
            for await isRunning in changes { autoLock?.videoChanged(isRunning: isRunning) }
        }
    }

    /// A sign that somebody uses the app, from the monitor of the Mac or of iPhone and iPad.
    func registerActivity() {
        autoLock?.registerActivity()
        // Second, because the first may find out that the time is over.
        userDidReturn()
    }

    /// The app is in front of the user again, or the user did something in it. Cheap enough for every event. A lock
    /// itself does not call it, because the user may be away.
    /// The task ends when a possible prompt is answered.
    @discardableResult
    public func userDidReturn() -> Task<Void, Never>? {
        guard mayAskByItself, !isCovered, !sharing.isSharing, case .locked(let unlock) = phase else { return nil }
        return Task {
            await unlock.refreshBiometrics()
            // Things may have changed meanwhile; from here to the start of the unlocking nothing can.
            guard mayAskByItself, !isCovered, !sharing.refresh(), case .locked(let current) = phase,
                current === unlock
            else { return }
            mayAskByItself = false
            await unlock.unlockWithBiometrics()
        }
    }

    /// Whether a new recovery key waits for the confirmation that it is written down.
    var hasUnconfirmedRecoveryKey: Bool {
        if case .recoveryKey = phase { return true }
        if case .recoveryKey = keys.screen { return true }
        return false
    }

    struct SyncSettingsID: Equatable {
        let isUnlocked: Bool
        let revision: Int?
        let pause: SyncState.Pause?
        let isIdle: Bool
    }

    /// Changes with what `SyncModel.refresh` reads for the settings, but not with every step of a transfer.
    var syncSettingsID: SyncSettingsID {
        let revision: Int? = if case .unlocked(let browser) = phase { browser.revision } else { nil }
        return SyncSettingsID(
            isUnlocked: sync.isUnlocked, revision: revision, pause: sync.state.pause,
            isIdle: sync.state.phase == .idle)
    }

    func openSettings() {
        guard case .unlocked = phase, viewer == nil else { return }
        isShowingSettings = true
    }

    func closeSettings() {
        keys.cancel()
        isShowingSettings = false
    }

    private func showSetup() {
        phase = .setup(
            SetupModel(gate: gate) { [weak self] key in
                self?.showRecoveryKey(key)
            })
    }

    private func showJoin() {
        phase = .join(
            JoinModel(
                gate: gate, onJoin: { [weak self] in self?.showOpenVault() },
                onForgottenPassword: { [weak self] in self?.showJoinRecovery() },
                onOutdated: { [weak self] in await self?.restart() }))
    }

    private func showJoinRecovery() {
        phase = .joinRecovery(
            RecoveryModel(
                gate: gate, onUnlock: { [weak self] in self?.showOpenVault() },
                onCancel: { [weak self] in self?.showJoin() }, onOutdated: { [weak self] in await self?.restart() }))
    }

    /// What was offered no longer holds.
    private func restart() async {
        switch phase {
        case .join, .joinRecovery: phase = .loading
        default: return
        }
        await start()
    }

    private func showRecoveryKey(_ key: RecoveryKeyCode) {
        phase = .recoveryKey(
            RecoveryKeyModel(key: key, clipboard: clipboard) { [weak self] in self?.showOpenVault() })
    }

    /// The one step into the unlocked vault. After a lock that came meanwhile it asks for the password.
    private func showOpenVault() {
        // Confirming the recovery key may come long after the vault was opened.
        guard !sharing.refresh(), gate.isOpen else { return showLocked() }
        let browser = VaultBrowser(
            service: service, defaults: defaults, onOpenFile: { [weak self] in self?.openViewer(for: $0) },
            // The Lock button.
            onLocked: { [weak self] in self?.beginLocking(isByHand: true) })
        browser.isCovered = isCovered
        browser.backgroundImport = backgroundImport
        browser.backgroundHold = backgroundHold
        browser.onImportProgress = { [weak self, weak browser] in
            self?.autoLock?.workDidProgress(browser?.isImportRunning == true ? .importing : nil)
            // It may have locked the vault, which ends the import.
            if browser?.isImportRunning == true { self?.backgroundHold?.keep(.importing) }
        }
        browser.onImportEnd = { [weak self] in
            self?.autoLock?.screen.workDidEnd(.importing)
            self?.backgroundHold?.end(.importing)
        }
        browser.onPhotoCheckProgress = { [weak self, weak browser] in
            self?.autoLock?.workDidProgress(browser?.isPhotoCheckRunning == true ? .checkingPhotos : nil)
        }
        browser.onPhotoCheckEnd = { [weak self] in self?.autoLock?.screen.workDidEnd(.checkingPhotos) }
        browser.onUnreportedFiles = { [weak self] in self?.addUnreportedFiles($0) }
        browser.notImportedCount = unreportedFileCount
        unreportedFileCount = 0
        phase = .unlocked(browser)
        keys.vaultDidOpen()
        sync.vaultDidOpen()
        // The vault can be opened without an event that counts as activity, for example with VoiceOver.
        autoLock?.registerActivity()
        Task { await takeOverSharedFiles() }
    }

    /// Moves files from the share extension to the open vault. Call it when some may have come; without any it is cheap.
    /// The new files appear as any other change of the catalog.
    public func takeOverSharedFiles() async {
        guard case .unlocked(let browser) = phase else { return }
        let problems: [SharedFileProblem]
        do { problems = try await service.takeOverSharedFiles() } catch {
            // A lock ends it, and the next unlock starts it again.
            guard !(error is CancellationError), VaultError(error) != .locked else { return }
            problems = [.failed(VaultError(error))]
        }
        guard !browser.isLocked, !problems.hasSameItems(as: reportedSharedFiles) else { return }
        // Another message is not replaced; the next take-over finds the same files.
        guard problems.isEmpty || browser.problem == nil else { return }
        reportedSharedFiles = problems
        if !problems.isEmpty { browser.problem = .sharedFilesWait(problems) }
    }

    /// The import may end only after the next unlock.
    private func addUnreportedFiles(_ count: Int) {
        if case .unlocked(let browser) = phase, !browser.isLocked {
            browser.notImportedCount += count
        } else {
            unreportedFileCount += count
        }
    }

    private func openViewer(for entry: CatalogEntry) {
        guard case .unlocked(let browser) = phase else { return }
        viewer?.close()
        viewer = ViewerModel(
            service: service, entry: entry, folderItems: browser.items,
            folderName: browser.isShowingResults
                ? String(localized: .mainWindow("Search Results")) : browser.currentFolder?.entry.name,
            onClose: { [weak self] in
                // The view of an older viewer may disappear after a new one is open, which is not closed.
                if case .closed = self?.viewer?.content { self?.viewer = nil }
            },
            onLocked: { [weak self] in self?.beginLocking() },
            onDeleted: { [weak self, weak browser] in
                if case .closed = self?.viewer?.content { self?.viewer = nil }
                browser?.problem = .openFileDeleted
            },
            // Also locks the vault when it is.
            isSharing: { [weak self] in self?.sharing.refresh() ?? true },
            playbackSession: makePlaybackSession(),
            onThumbnailChange: { [weak browser] in browser?.thumbnailsDidChange() })
    }

    /// Call it when a change from another device was applied to the vault. Shows the new state; when the open file is
    /// gone, its viewer closes with a message.
    public func vaultDidChange() async {
        guard case .unlocked(let browser) = phase else { return }
        browser.thumbnailVersion = sync.state.thumbnailVersion
        browser.replacedThumbnailVersion = sync.state.replacedThumbnailVersion
        await browser.reload()
        await viewer?.refresh()
    }

    /// Files are being transferred, confirmed or removed from this device, or thumbnails have arrived. Reads only what is
    /// on the screen.
    private func contentDidMove() async {
        guard case .unlocked(let browser) = phase else { return }
        browser.thumbnailVersion = sync.state.thumbnailVersion
        browser.replacedThumbnailVersion = sync.state.replacedThumbnailVersion
        await browser.refreshShownStatuses()
        await viewer?.refresh()
    }

    private func showLocked() {
        viewer?.close()
        viewer = nil
        let unlock = UnlockModel(
            gate: gate, onUnlock: { [weak self] in self?.showOpenVault() },
            onForgottenPassword: { [weak self] in self?.showRecovery() })
        phase = .locked(unlock)
        Task { await unlock.refreshBiometrics() }
    }

    private func showRecovery() {
        phase = .recovery(
            RecoveryModel(
                gate: gate, onUnlock: { [weak self] in self?.showOpenVault() },
                onCancel: { [weak self] in self?.showLocked() }))
    }
}

extension [SharedFileProblem] {
    /// The files come in any order.
    fileprivate func hasSameItems(as other: Self) -> Bool {
        count == other.count && allSatisfy { item in count { $0 == item } == other.count { $0 == item } }
    }
}

extension VaultError {
    /// Any error of a `VaultService`; one it should not throw becomes `.storage` without its description,
    /// which could contain a name or a path.
    init(_ error: any Error) {
        self = error as? VaultError ?? .storage(code: -1)
    }
}
