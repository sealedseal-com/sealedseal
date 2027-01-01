import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite(.timeLimit(.minutes(1))) struct SyncModelTests {
    private struct WrongPhase: Error {}

    private let password = "correct horse battery"

    private func unlockedModel(_ service: InMemoryVaultService) async throws -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        unlock.password = password
        await unlock.submit()
        return model
    }

    /// Waits for the change itself, not for a time.
    private func wait(_ isExpected: @escaping @MainActor @Sendable () -> Bool) async {
        for await isDone in Observations({ isExpected() }) where isDone { return }
    }

    private func state(_ change: (inout SyncState) -> Void) -> SyncState {
        var state = SyncState()
        state.phase = .idle
        change(&state)
        return state
    }

    // MARK: Status

    @Test func statusSaysFirstWhatStopsTheSync() {
        #expect(VaultSyncStatus(SyncState()) == nil)
        #expect(VaultSyncStatus(state { _ in }) == .synchronized)
        #expect(VaultSyncStatus(state { $0.phase = .fetching }) == .synchronizing)
        #expect(VaultSyncStatus(state { ($0.waitingBytes, $0.waitingChanges) = (5, 2) }) == .uploading(bytes: 5))
        #expect(VaultSyncStatus(state { $0.waitingChanges = 2 }) == .waitingChanges(2))
        // Only what can be sent now counts as being uploaded.
        #expect(VaultSyncStatus(state { ($0.waitingBytes, $0.wifiBytes) = (5, 3) }) == .uploading(bytes: 2))
        #expect(VaultSyncStatus(state { ($0.waitingBytes, $0.wifiBytes) = (5, 5) }) == .waitingForWiFi(bytes: 5))
        #expect(VaultSyncStatus(state { $0.loadedItems = 3 }) == .loadingCatalog(items: 3))
        #expect(VaultSyncStatus(state { $0.failure = .cloud(code: 1) }) == .failed(.cloud(code: 1)))
        let pauses: [(SyncState.Pause, VaultSyncStatus)] = [
            (.offline, .offline), (.stalled, .stalled), (.busy, .busy()), (.storageFull, .storageFull),
            (.deviceFull, .deviceFull),
            (.noAccount, .signedOut),
            (.otherAccount, .otherAccount), (.otherVault, .otherVault), (.removedFromCloud, .removedFromCloud),
        ]
        for (pause, status) in pauses {
            let paused = state { ($0.pause, $0.waitingBytes, $0.failure) = (pause, 5, .cloud(code: 1)) }
            #expect(VaultSyncStatus(paused) == status)
        }
    }

    /// A percentage that does not move is not enough.
    @Test func statusSaysWhyTransfersStand() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let busy = try #require(VaultSyncStatus(state { ($0.pause, $0.retryAt) = (.busy, date) }))
        #expect(busy == .busy(until: date))
        let time = date.formatted(.dateTime.hour().minute())
        #expect(String(localized: busy.title).contains(time))
        #expect(try String(localized: #require(busy.explanation)).contains(time))
        #expect(VaultSyncStatus.stalled.explanation != nil)

        let resumed = VaultSyncStatus(state { ($0.waitingBytes, $0.wasInterrupted) = (5, true) })
        #expect(resumed == .uploading(bytes: 5, wasInterrupted: true))
        #expect(resumed?.explanation != nil)
        #expect(VaultSyncStatus.uploading(bytes: 5).explanation == nil)
    }

    @Test func fullStorageIsShownUntilResolved() async throws {
        let service = InMemoryVaultService(password: password)
        let sync = try await unlockedModel(service).sync
        service.setSyncState(state { $0.pause = .storageFull })
        await wait { sync.status == .storageFull }
        #expect(sync.status?.canTryAgain == true)
        await sync.tryAgain()
        #expect(await service.syncCount == 1)
        #expect(sync.status == .storageFull)
        service.setSyncState(state { _ in })
        await wait { sync.status == .synchronized }
    }

    /// The chunks of a video being played come one after another.
    @Test func contentForReaderIsShownOnceASecond() async {
        let service = InMemoryVaultService(password: password)
        let (pauses, pause) = AsyncStream<(Duration, CheckedContinuation<Void, Never>)>.makeStream()
        let sync = SyncModel(service: service) { duration in
            await withCheckedContinuation { _ = pause.yield((duration, $0)) }
        }
        var waiting = pauses.makeAsyncIterator()
        var last = await waiting.next()
        let changes: [((inout SyncState) -> Void, isSlow: Bool)] = [
            ({ $0.contentVersion = 1 }, true),
            ({ ($0.contentVersion, $0.cacheVersion) = (1, 1) }, true),
            ({ ($0.contentVersion, $0.cacheVersion, $0.waitingBytes) = (1, 1, 5) }, false),
        ]
        for (change, isSlow) in changes {
            service.setSyncState(state(change))
            last?.1.resume()
            last = await waiting.next()
            if isSlow { #expect(last.map { $0.0 >= .seconds(1) } == true) }
            #expect(sync.state == state(change))
        }
        last?.1.resume()
    }

    /// What comes during the pause is skipped except for the newest state.
    @Test func progressIsShownOnlyAfterAPause() async {
        let service = InMemoryVaultService(password: password)
        let (pauses, pause) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let sync = SyncModel(service: service) { duration in
            #expect(duration >= .milliseconds(250))
            await withCheckedContinuation { _ = pause.yield($0) }
        }
        var waiting = pauses.makeAsyncIterator()
        let first = await waiting.next()
        for bytes in 1...50 { service.setSyncState(state { $0.waitingBytes = Int64(bytes) }) }
        #expect(sync.status == nil)
        first?.resume()
        let second = await waiting.next()
        #expect(sync.status == .uploading(bytes: 50))
        second?.resume()
    }

    @Test func changedCatalogIsLoadedAgain() async throws {
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        await browser.reload()
        _ = try await service.createFolder(named: "From another device", in: nil)
        service.setSyncState(state { $0.catalogVersion = 1 })
        await wait { browser.items.count == 1 }
    }

    private struct Fixture {
        let model: AppModel
        let browser: VaultBrowser
        let file: FileID
    }

    /// One file in the open folder, with sync on.
    private func makeFixture(_ service: InMemoryVaultService) async throws -> Fixture {
        let model = try await unlockedModel(service)
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        await service.setSynchronized(true)
        let file = try await service.addFile(named: "a.txt", content: Data("made up".utf8)).id
        await browser.reload()
        return Fixture(model: model, browser: browser, file: file)
    }

    /// Neither a transfer nor its end changes the catalog.
    @Test func runningTransferIsShownWithoutLoadingCatalog() async throws {
        let service = InMemoryVaultService(password: password)
        let fixture = try await makeFixture(service)
        let (model, browser, file) = (fixture.model, fixture.browser, fixture.file)
        let hidden = try await service.addFile(named: "b.txt", content: Data("made up".utf8)).id
        await browser.open(file)
        let viewer = try #require(model.viewer)
        await viewer.load()
        service.setSyncState(state { _ in })
        await wait { model.sync.status == .synchronized && browser.items.count == 2 }
        let revision = browser.revision

        // As the row does; the list and the grid may show it at once.
        for _ in 0..<2 { browser.rowAppeared(file) }
        browser.rowDisappeared(file)
        for expected in [ItemState.uploading(percent: 40), .uploading(percent: 80), .onDevice] {
            await service.setState(expected, of: file)
            await service.setState(expected, of: hidden)
            let progress = if case .uploading(let percent) = expected { [file: percent] } else { [FileID: Int]() }
            service.setSyncState(state { $0.progress = progress })
            await wait { browser.statuses[file]?.state == expected && viewer.status?.state == expected }
        }
        #expect(browser.revision == revision)
        #expect(browser.statuses[hidden] == nil)

        browser.rowDisappeared(file)
        #expect(browser.shownRows.isEmpty)
    }

    @Test func statusBarMovesOnlyWithTheUpload() async throws {
        let (file, other) = (FileID(), FileID())
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        let uploading = state { ($0.waitingBytes, $0.progress, $0.moving) = (5, [file: 40], [file]) }
        func motion(_ change: (inout SyncState) -> Void) async -> TransferMotion? {
            var state = uploading
            change(&state)
            service.setSyncState(state)
            await wait { model.sync.state == state }
            return model.sync.motion
        }
        #expect(await motion { _ in } == .up)
        // It stands, or something else moves.
        #expect(await motion { $0.moving = [] } == nil)
        #expect(await motion { ($0.moving, $0.downloadProgress) = ([other], [other: 10]) } == nil)
        // The last progress may be from a moment ago.
        for pause in [SyncState.Pause.offline, .stalled, .busy, .storageFull, .noAccount] {
            #expect(await motion { $0.pause = pause } == nil, "\(pause)")
        }
        #expect(await motion { ($0.waitingBytes, $0.progress, $0.moving) = (0, [:], []) } == nil)
        #expect(await motion { _ in } == .up)
        await model.beginLocking().value
        #expect(model.sync.state == uploading)
        #expect(model.sync.motion == nil)
    }

    /// The row, the header of the viewer and the end of the motion, all without a change of the percentage.
    @Test func statusFollowsMotion() async throws {
        let service = InMemoryVaultService(password: password)
        let fixture = try await makeFixture(service)
        let (model, browser, file) = (fixture.model, fixture.browser, fixture.file)
        await browser.open(file)
        let viewer = try #require(model.viewer)
        await viewer.load()
        service.setSyncState(state { _ in })
        await wait { model.sync.status == .synchronized && browser.items.count == 1 }
        browser.rowAppeared(file)
        await service.setState(.downloading(percent: 40), of: file)
        for (moving, pause) in [
            ([file], nil), ([], nil), ([file], nil), ([file], .offline), ([file], .storageFull), ([], .stalled),
        ] as [(Set<FileID>, SyncState.Pause?)] {
            service.setSyncState(state { ($0.downloadProgress, $0.moving, $0.pause) = ([file: 40], moving, pause) })
            let expected = ItemStatus(
                state: .downloading(percent: 40), isMoving: !moving.isEmpty && pause != .offline)
            await wait { browser.statuses[file] == expected && viewer.status == expected }
        }
        await model.beginLocking().value
        #expect(browser.statuses.isEmpty)
    }

    /// Of a video that is only played, so there is no progress and the sync has nothing to do.
    @Test func contentLoadedForReaderIsShown() async throws {
        let service = InMemoryVaultService(password: password)
        let fixture = try await makeFixture(service)
        let (model, browser, file) = (fixture.model, fixture.browser, fixture.file)
        await service.setState(.inCloudOnly, of: file)
        service.setSyncState(state { _ in })
        await browser.open(file)
        let viewer = try #require(model.viewer)
        await viewer.load()
        browser.rowAppeared(file)
        await wait { model.sync.status == .synchronized && viewer.status?.state == .inCloudOnly }
        // The start of the sync loads the list, which may still run; a newer load replaces it.
        await browser.reload()
        let revision = browser.revision
        for (version, expected) in [ItemState.partial(percent: 12), .partial(percent: 25), .onDevice].enumerated() {
            await service.setState(expected, of: file)
            service.setSyncState(state { $0.contentVersion = version + 1 })
            await wait { viewer.status?.state == expected && browser.statuses[file]?.state == expected }
        }
        // The cache was cleaned.
        await service.setState(.inCloudOnly, of: file)
        service.setSyncState(state { ($0.contentVersion, $0.cacheVersion) = (3, 1) })
        await wait { viewer.status?.state == .inCloudOnly && browser.statuses[file]?.state == .inCloudOnly }
        #expect(browser.revision == revision)
    }

    /// The size on this device in the sidebar.
    @Test func totalFollowsContentWithoutLoadingList() async throws {
        let service = InMemoryVaultService(password: password, chunkSize: 1000)
        let model = try await unlockedModel(service)
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        browser.pauseUsageUpdates = { _ in await Task.yield() }
        await service.setSynchronized(true)
        let file = try await service.addFile(named: "a.mov", content: Data(count: 3500)).id
        await service.setState(.inCloudOnly, of: file)
        service.setSyncState(state { _ in })
        await wait { model.sync.status == .synchronized && browser.usage != nil }
        await browser.reload()
        #expect(browser.usage == StorageUsage(vaultBytes: 3500, localBytes: 0))
        let revision = browser.revision

        // Without any row on the screen.
        for (version, chunks) in [1, 3].enumerated() {
            await service.setState(.downloading(percent: 20), of: file, localChunks: chunks)
            service.setSyncState(state { ($0.contentVersion, $0.downloadProgress) = (version + 1, [file: 20]) })
            await wait { browser.usage?.localBytes == Int64(chunks * 1000) }
        }
        await service.setState(.onDevice, of: file)
        service.setSyncState(state { $0.contentVersion = 3 })
        await wait { browser.usage?.localBytes == 3500 }
        await service.setState(.inCloudOnly, of: file)
        service.setSyncState(state { ($0.contentVersion, $0.cacheVersion) = (3, 1) })
        await wait { browser.usage?.localBytes == 0 }
        #expect(browser.revision == revision)
    }

    @Test func fileDeletedElsewhereClosesViewer() async throws {
        let service = InMemoryVaultService(password: password)
        let fixture = try await makeFixture(service)
        let (model, browser, file) = (fixture.model, fixture.browser, fixture.file)
        await browser.open(file)
        await model.viewer?.load()
        try await service.moveToTrash(file)
        try await service.deletePermanently(file)
        service.setSyncState(state { $0.catalogVersion = 1 })
        await wait { model.viewer == nil }
        #expect(browser.problem == .openFileDeleted)
        #expect(browser.items.isEmpty)
    }

    // MARK: Leaving the app

    /// Only when the system has everything, only for a lot of content, and once on this device.
    @Test func largeUploadSaysOnceThatAppMayBeLeft() async throws {
        let (service, defaults) = (InMemoryVaultService(password: password), MemoryDefaults())
        let sync = SyncModel(service: service, defaults: defaults) { _ in await Task.yield() }
        sync.vaultDidOpen()
        var isImporting = false
        sync.isImporting = { isImporting }
        func show(_ requests: Int, _ bytes: Int64, isHandedOver: Bool, _ pause: SyncState.Pause? = nil) async {
            // When the second state is there, the first one has had all its effects.
            for changes in 1...2 {
                let new = state {
                    ($0.transferRequests, $0.waitingBytes, $0.isHandedOver) = (requests, bytes, isHandedOver)
                    ($0.pause, $0.waitingChanges) = (pause, changes)
                }
                service.setSyncState(new)
                await wait { sync.state == new }
            }
        }
        await show(1, 40_000_000, isHandedOver: true)
        #expect(!sync.showsUploadHint)
        await show(2, 2_000_000_000, isHandedOver: false)
        #expect(!sync.showsUploadHint)
        await show(2, 2_000_000_000, isHandedOver: true, .storageFull)
        #expect(!sync.showsUploadHint)
        // Another file is still being imported.
        isImporting = true
        await show(2, 1_900_000_000, isHandedOver: true)
        #expect(!sync.showsUploadHint)
        isImporting = false
        // Some of it is already sent.
        await show(2, 30_000_000, isHandedOver: true)
        #expect(sync.showsUploadHint)

        // A lock hides it before the user has read it, so the next upload says it again.
        sync.vaultDidLock()
        #expect(!sync.showsUploadHint)
        sync.vaultDidOpen()
        await show(3, 2_000_000_000, isHandedOver: true)
        #expect(sync.showsUploadHint)
        sync.confirmUploadHint()
        #expect(!sync.showsUploadHint)
        await show(4, 3_000_000_000, isHandedOver: true)
        #expect(!sync.showsUploadHint)
        let texts = try UploadTaskText.hint(isForWiFi: true).map { try StringCatalogTests.text($0, in: "cs") }
        #expect(texts.count == 3 && texts[1].contains("Wi-Fi") && texts.last?.contains("odemknete") == true)
        #expect(UploadTaskText.hint(isForWiFi: false).count == 2)
    }

    /// The system may have the operations of a file that waits for Wi-Fi, but nobody knows whether it goes on with them.
    @Test func waitingForWiFiDoesNotSayThatAppMayBeLeft() async throws {
        let service = InMemoryVaultService(password: password)
        let sync = SyncModel(service: service, defaults: MemoryDefaults()) { _ in await Task.yield() }
        sync.vaultDidOpen()
        func show(_ waiting: Set<FileID>) async {
            for changes in 1...2 {
                let new = state {
                    ($0.transferRequests, $0.waitingBytes, $0.isHandedOver) = (1, 2_000_000_000, true)
                    ($0.waitingForWiFi, $0.waitingChanges) = (waiting, changes)
                }
                service.setSyncState(new)
                await wait { sync.state == new }
            }
        }
        await show([FileID()])
        #expect(!sync.showsUploadHint)
        await show([])
        #expect(sync.showsUploadHint && sync.largeFilesWaitForWiFi == true)
    }

    @Test func wifiSettingChanges() async throws {
        let model = try await unlockedModel(InMemoryVaultService(password: password))
        #expect(model.sync.largeFilesWaitForWiFi == nil)
        await model.sync.refresh()
        #expect(model.sync.largeFilesWaitForWiFi == true)
        await model.sync.setLargeFilesWaitForWiFi(false)
        #expect(model.sync.largeFilesWaitForWiFi == false)
    }

    // MARK: Turning on

    /// The window speaks of iCloud from then on, although no other device has changed anything.
    @Test func windowLearnsThatVaultSynchronizes() async throws {
        let service = InMemoryVaultService(password: password)
        await service.setCloudVault(.none)
        let model = try await unlockedModel(service)
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        await browser.reload()
        #expect(!browser.isSynchronized)
        await model.sync.turnOn()
        await wait { browser.isSynchronized }
    }

    @Test func vaultIsConnected() async throws {
        let service = InMemoryVaultService(password: password)
        await service.setCloudVault(.none)
        let sync = try await unlockedModel(service).sync
        await sync.refresh()
        #expect(sync.cloud == CloudVaultState.none)
        await sync.turnOn()
        #expect(sync.error == nil)
        await wait { sync.status == .synchronized }
    }

    /// Connecting is for good, so it must not happen when another vault is there.
    @Test func otherVaultInCloudIsNotTouched() async throws {
        let service = InMemoryVaultService(password: password)
        await service.setCloudVault(.none)
        let sync = try await unlockedModel(service).sync
        await sync.refresh()
        await service.setCloudVault(.found)
        await sync.turnOn()
        #expect(sync.cloud == .found)
        #expect(await !service.isSyncing)
    }

    @Test(arguments: [(CloudVaultState.unknown, VaultError.cloudUnavailable), (.noAccount, .noCloudAccount)])
    func unavailableCloudIsReported(cloud: CloudVaultState, error: VaultError) async throws {
        let service = InMemoryVaultService(password: password)
        await service.setCloudVault(cloud)
        let model = try await unlockedModel(service)
        await model.sync.turnOn()
        #expect(model.sync.error == error)
        #expect(await !service.isSyncing)
        await model.lock()
        #expect(model.sync.error == nil)
        #expect(model.sync.cloud == nil)
    }

    // MARK: Keep everything on this Mac

    @Test func keepingEverythingIsOnUntilTurnedOff() async throws {
        let service = InMemoryVaultService(password: password)
        let sync = try await unlockedModel(service).sync
        await sync.refresh()
        #expect(sync.keepsEverything == true)
        await sync.setKeepsEverything(false)
        #expect(await !service.keepsEverythingOnDevice())
        #expect(sync.keepsEverything == false)
    }

    /// The system shows it outside the app, so there is nothing to say which files are uploaded.
    @Test func uploadTaskShowsOnlySizes() {
        #expect(String(localized: UploadTaskText.title) == "Uploading to iCloud")
        var subtitle = UploadTaskText.subtitle(done: 120_000_000, total: 3_200_000_000)
        subtitle.locale = Locale(identifier: "en_US")
        #expect(String(localized: subtitle) == "120 MB of 3.2 GB")
        #expect(String(localized: UploadTaskText.handedOver) == "The rest is uploaded in the background")
    }
}

extension SyncModelTests {
    /// The vault learns which rows can be seen. An upload of another device is not one of this device.
    @Test func uploadOfOtherDeviceIsFollowedOnlyWhileSeen() async throws {
        let service = InMemoryVaultService(password: password)
        let fixture = try await makeFixture(service)
        let (model, browser, file) = (fixture.model, fixture.browser, fixture.file)
        browser.pauseUsageUpdates = { _ in await Task.yield() }
        service.setSyncState(state { _ in })
        await wait { model.sync.status == .synchronized && browser.items.count == 1 }
        browser.rowAppeared(file)
        while await service.shownItems != [file] { await Task.yield() }
        await service.setState(.uploadingElsewhere(percent: 13), of: file)
        service.setSyncState(state { ($0.uploadsElsewhere, $0.moving) = ([file: 1000], [file]) })
        await wait { browser.statuses[file]?.state == .uploadingElsewhere(percent: 13) }
        #expect(model.sync.status == .synchronized && model.sync.motion == nil)

        model.isCovered = true
        while await !service.shownItems.isEmpty { await Task.yield() }
        model.isCovered = false
        while await service.shownItems != [file] { await Task.yield() }
        browser.rowDisappeared(file)
        while await !service.shownItems.isEmpty { await Task.yield() }
    }
}
