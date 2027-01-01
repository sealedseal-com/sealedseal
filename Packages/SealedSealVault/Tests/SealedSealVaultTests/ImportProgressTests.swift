#if os(macOS)
import AppKit
import SealedSealCore
import SwiftUI
import Testing

@testable import SealedSealUI
@testable import SealedSealVault

/// The displayed progress of a real import, from the storage to the pixels, without a window.
@MainActor @Suite(.timeLimit(.minutes(5)), .watchdog) struct ImportProgressTests {
    private let place = TemporaryPlace()

    /// How many points of the row with the bar are filled. Nothing else in the row is teal.
    private func filledWidth(in host: NSView, scale: Int) throws -> Double {
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        // With so many pixels for a point whatever the screen of the machine has.
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let filled = (0..<bitmap.pixelsWide).count { column in
            guard let color = bitmap.colorAt(x: column, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            else { return false }
            return min(color.greenComponent, color.blueComponent) - color.redComponent > 0.15
        }
        return Double(filled) * host.bounds.width / Double(bitmap.pixelsWide)
    }

    @Test(arguments: [1, 2])
    func barMovesWhileLargeFileIsEncrypted(scale: Int) async throws {
        let service = StoredVaultService(root: place.root, hasher: FastHasher())
        _ = try await service.createVault(password: "made-up password")
        // As large as the video for which the bar stood still, but without data on the disk.
        let source = place.directory.appending(path: "a.mov")
        #expect(FileManager.default.createFile(atPath: source.path, contents: nil))
        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: 174_000_000)
        try file.close()

        let vault = PacedVault(service)
        let browser = VaultBrowser(service: vault, onLocked: {})
        // One view all the time, as in the window.
        let host = NSHostingView(rootView: ShownImport(browser: browser))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 20)
        let importing = Task { await browser.importFiles([source], into: nil) }
        var widths: [Double] = []
        for await step in vault.steps {
            guard case .encrypting(let part) = step else {
                Issue.record("\(step)")
                vault.continueImport()
                continue
            }
            // The view is updated in a later turn of the run loop.
            var width = -1.0
            for _ in 0..<500 where abs(width - 120 * part) > 2 {
                try? await Task.sleep(for: .milliseconds(2))
                width = (try? filledWidth(in: host, scale: scale)) ?? -1
            }
            #expect(abs(width - 120 * part) <= 2, "\(part)")
            widths.append(width)
            vault.continueImport()
        }
        await importing.value
        #expect(browser.importOutcome?.failures.isEmpty == true)
        // The start and 42 chunks, each of them visibly further.
        #expect(widths.count == 43)
        #expect(zip(widths, widths.dropFirst()).allSatisfy { $0 < $1 }, "\(widths)")
    }

    /// The app may be suspended after that, so nothing may stay locked, coordinated or unfinished.
    @Test func importInterruptedInBackgroundLeavesNothing() async throws {
        let service = StoredVaultService(root: place.root, hasher: FastHasher())
        _ = try await service.createVault(password: "made-up password")
        let source = place.directory.appending(path: "a.mov")
        #expect(FileManager.default.createFile(atPath: source.path, contents: nil))
        let file = try FileHandle(forWritingTo: source)
        try file.truncate(atOffset: 40_000_000)
        try file.close()

        let time = ExpiringTime()
        let backgroundImport = BackgroundImport(time: time, expirationLimit: .seconds(60))
        let vault = PacedVault(service)
        let browser = VaultBrowser(service: vault, onLocked: {})
        browser.backgroundImport = backgroundImport
        let importing = Task { await browser.importFiles([source], into: nil) }
        var steps = 0
        for await _ in vault.steps {
            steps += 1
            if steps == 3 {
                #expect(try stored().contains { $0.hasPrefix("staging/") })
                backgroundImport.sceneChanged(to: .background)
                // The handler holds this thread, so nobody can let the import go on later; two more steps of ten.
                for _ in 0..<3 { vault.continueImport() }
                time.expire()
                // The app may be suspended now.
                #expect(!time.isHeld)
                #expect(try stored().allSatisfy { !$0.hasPrefix("staging/") })
            }
            vault.continueImport()
        }
        await importing.value
        #expect(steps >= 3)
        #expect(browser.importOutcome?.failures.map(\.error) == [.importInterrupted])
        #expect(try await service.children(of: nil).isEmpty)
        #expect(try stored().allSatisfy { !$0.hasPrefix("staging/") && !$0.hasPrefix("chunks/") })
        // Would wait for ever if the import still held the coordinated read.
        let isWritable = await withCheckedContinuation { continuation in
            NSFileCoordinator().coordinate(with: [.writingIntent(with: source)], queue: OperationQueue()) {
                continuation.resume(returning: $0 == nil)
            }
        }
        #expect(isWritable)
    }

    private func stored() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: place.root.path)
    }
}

/// Time in the background that ends when the test says so.
@MainActor private final class ExpiringTime: BackgroundTime {
    let remaining = Duration.seconds(30)
    private(set) var isHeld = false
    private(set) var expire: @MainActor () -> Void = {}

    func begin(onExpiration: @escaping @MainActor () -> Void) {
        isHeld = true
        expire = onExpiration
    }

    func end() { isHeld = false }
}

private struct ShownImport: View {
    let browser: VaultBrowser

    var body: some View {
        if let progress = browser.importProgress {
            ImportStatus(progress: progress).frame(width: 400, height: 20).environment(\.colorScheme, .dark)
        }
    }
}

private final class ImportThread: TaskExecutor {
    let queue = DispatchQueue(label: "ImportProgressTests.import")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// The real vault whose import waits after every step until the test has seen it.
///
/// The import runs on a thread of its own. Three of these tests run at the same time, and if each held a thread of the
/// cooperative pool, a machine with three cores would have none left for `Task.sleep`, for which the tests wait.
private struct PacedVault: VaultService {
    let steps: AsyncStream<ImportStep>
    private let vault: StoredVaultService
    private let continuation: AsyncStream<ImportStep>.Continuation
    private let seen = DispatchSemaphore(value: 0)
    private let thread = ImportThread()

    init(_ vault: StoredVaultService) {
        self.vault = vault
        (steps, continuation) = AsyncStream.makeStream()
    }

    func continueImport() { seen.signal() }

    func importFile(
        at source: URL, named name: String?, into parent: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry {
        defer { continuation.finish() }
        return try await withTaskExecutorPreference(thread) {
            try await vault.importFile(at: source, named: name, into: parent) { step in
                dispatchPrecondition(condition: .onQueue(thread.queue))
                progress(step)
                continuation.yield(step)
                seen.wait()
            }
        }
    }

    func vaultExists() async throws -> Bool { try await vault.vaultExists() }
    func createVault(password: String) async throws -> RecoveryKeyCode {
        try await vault.createVault(password: password)
    }
    func unlock(password: String) async throws { try await vault.unlock(password: password) }
    func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        try await vault.unlock(recoveryKey: recoveryKey, newPassword: newPassword)
    }
    func changePassword(from current: String, to new: String) async throws {
        try await vault.changePassword(from: current, to: new)
    }
    func replaceRecoveryKey(password: String) async throws -> RecoveryKeyCode {
        try await vault.replaceRecoveryKey(password: password)
    }
    func cloudVault() async throws -> CloudVaultState { try await vault.cloudVault() }
    func joinVault(password: String) async throws { try await vault.joinVault(password: password) }
    func joinVault(recoveryKey: RecoveryKeyCode, newPassword: String) async throws {
        try await vault.joinVault(recoveryKey: recoveryKey, newPassword: newPassword)
    }
    func startSync() async throws { try await vault.startSync() }
    func resolveRemovedVault(uploadAgain: Bool) async throws {
        try await vault.resolveRemovedVault(uploadAgain: uploadAgain)
    }
    func useCurrentAccount() async throws { try await vault.useCurrentAccount() }
    func itemsWithMissingContent() async throws -> [CatalogEntry] { try await vault.itemsWithMissingContent() }
    func incompleteFileCount() async throws -> Int { try await vault.incompleteFileCount() }
    func syncNow() async throws { try await vault.syncNow() }
    func keepsEverythingOnDevice() async -> Bool { await vault.keepsEverythingOnDevice() }
    func setKeepsEverythingOnDevice(_ keeps: Bool) async throws { try await vault.setKeepsEverythingOnDevice(keeps) }
    nonisolated var syncStates: AsyncStream<SyncState> { vault.syncStates }
    func needsNewRecoveryKey() async throws -> Bool { try await vault.needsNewRecoveryKey() }
    func confirmRecoveryKey() async throws { try await vault.confirmRecoveryKey() }
    func biometricStatus() async throws -> BiometricStatus { try await vault.biometricStatus() }
    func turnOnBiometrics(password: String) async throws { try await vault.turnOnBiometrics(password: password) }
    func turnOffBiometrics() async throws { try await vault.turnOffBiometrics() }
    func unlockWithBiometrics(reason: String) async throws { try await vault.unlockWithBiometrics(reason: reason) }
    func lock() async { await vault.lock() }
    func item(_ id: FileID) async throws -> CatalogEntry { try await vault.item(id) }
    func children(of folder: FileID?) async throws -> [CatalogEntry] { try await vault.children(of: folder) }
    func path(to id: FileID) async throws -> [CatalogEntry] { try await vault.path(to: id) }
    func status(of id: FileID) async throws -> ItemStatus { try await vault.status(of: id) }
    func isSynchronized() async throws -> Bool { try await vault.isSynchronized() }
    func setMode(_ mode: StorageMode, of id: FileID) async throws { try await vault.setMode(mode, of: id) }
    func removeFromDevice(_ id: FileID) async throws -> Int { try await vault.removeFromDevice(id) }
    func usage() async throws -> StorageUsage { try await vault.usage() }
    func thumbnail(of id: FileID) async throws -> Data? { try await vault.thumbnail(of: id) }
    func setThumbnail(_ frame: CGImage, of id: FileID) async throws { try await vault.setThumbnail(frame, of: id) }
    func foldersWithPicture(among ids: [FileID]) async throws -> Set<FileID> {
        try await vault.foldersWithPicture(among: ids)
    }
    func setPicture(_ image: CGImage?, ofFolder id: FileID) async throws {
        try await vault.setPicture(image, ofFolder: id)
    }
    func createFolder(named name: String, in parent: FileID?) async throws -> CatalogEntry {
        try await vault.createFolder(named: name, in: parent)
    }
    func rename(_ id: FileID, to name: String) async throws -> CatalogEntry { try await vault.rename(id, to: name) }
    func move(_ id: FileID, into parent: FileID?) async throws -> CatalogEntry {
        try await vault.move(id, into: parent)
    }
    func takeOverSharedFiles() async throws -> [SharedFileProblem] { try await vault.takeOverSharedFiles() }
    func export(
        _ id: FileID, to target: URL, progress: @escaping @Sendable (ExportStep) -> Void
    ) async throws {
        try await vault.export(id, to: target, progress: progress)
    }
    func moveToTrash(_ id: FileID) async throws { try await vault.moveToTrash(id) }
    func trash() async throws -> [CatalogEntry] { try await vault.trash() }
    func restore(_ id: FileID) async throws -> CatalogEntry { try await vault.restore(id) }
    func deletePermanently(_ id: FileID) async throws { try await vault.deletePermanently(id) }
    func trashContents() async throws -> TrashContents { try await vault.trashContents() }
    func deletePermanently(_ ids: [FileID], of contents: TrashContents) async throws {
        try await vault.deletePermanently(ids, of: contents)
    }
    func openContent(_ id: FileID) async throws -> any ContentReader { try await vault.openContent(id) }
}
#endif
