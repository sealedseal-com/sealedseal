import Foundation
import ImageIO
import SealedSealCore
import Synchronization
import UniformTypeIdentifiers
import os

/// Seals files for a vault that this process does not open, so that the app can take them over later. Used by the share
/// extension, which has the key of the vault but never its database.
///
/// Nothing readable is ever written. The lock on a file being written is held only until `write` ends, because the
/// system ends a process suspended with a lock in a shared container.
public final class HandoffWriter: Sendable {
    private let container: URL
    private let folder: HandoffFolder
    private let environment: StorageEnvironment
    private let availableMemory: @Sendable () -> Int?
    /// Held also while a finished file is being shown to the app, so `close` cannot come between.
    private let key: Mutex<VaultKey?>
    private let session = Session(handleLock: nil)

    /// `container` is the directory for all vaults; `vaultKey` must be the one of the vault with `vaultID`.
    public convenience init(container: URL, vaultID: UUID, vaultKey: VaultKey) {
        self.init(
            container: container, vaultID: vaultID, vaultKey: vaultKey, environment: StorageEnvironment(),
            availableMemory: ThumbnailMemory.available)
    }

    init(
        container: URL, vaultID: UUID, vaultKey: VaultKey, environment: StorageEnvironment,
        availableMemory: @escaping @Sendable () -> Int?
    ) {
        self.container = container
        folder = HandoffFolder(container: container, vaultID: vaultID)
        self.environment = environment
        self.availableMemory = availableMemory
        key = Mutex(vaultKey)
    }

    /// Drops the key and stops a running `write`, which then leaves nothing behind. Only a file already being
    /// shown to the app is finished, and `close` returns after that. Every later `write` throws `StorageError.closed`.
    public func close() {
        session.close()
        key.withLock { $0 = nil }
    }

    /// Seals the file and returns only once it is whole and durable; until then the app cannot see it. On any error,
    /// cancellation or `close` nothing stays. The source is only ever read.
    ///
    /// The parameters are those of `VaultStore.importFile`. The original should be kept until the app has taken the
    /// file over.
    @concurrent
    public func write(
        _ source: URL, named name: String? = nil,
        progress: @escaping @Sendable (_ sealedBytes: Int64) -> Void = { _ in },
        phase: @escaping @Sendable (ImportPhase) -> Void = { _ in }
    ) async throws {
        try session.check()
        let name = try CatalogIndex.validatedName(name ?? source.lastPathComponent)
        guard let kind = CatalogCipher.kind(forFilename: name) else { throw StorageError.unsupportedType }
        let sealer = SourceSealer(
            fileSystem: environment.fileSystem, chunkSize: environment.chunkSize,
            sourceAccess: environment.sourceAccess, thumbnails: environment.thumbnails, session: session)
        try prepareFolder()

        // The same order as in an import, see there.
        let isInCloud = environment.sourceAccess.isOnlyInCloud(source)
        let found = try SourceState(of: source)
        if isInCloud { try sealer.checkFreeSpace(for: found, at: folder.url, isDownloaded: false) }
        let access = try await sealer.beginAccess(to: source, isInCloud: isInCloud, phase: phase)
        defer { access.end() }
        let state = try SourceState(of: access.url)
        guard (try? SourceState(of: source)) == state else { throw StorageError.sourceChanged }
        try sealer.checkFreeSpace(for: state, at: folder.url, isDownloaded: true)
        let time = environment.now()
        let originalDate =
            await OriginalDate.read(from: source, named: name, kind: kind, now: time) ?? state.modificationDate
        let id = FileID()
        var thumbnail: Data?
        if ThumbnailMemory.isEnough(for: source, kind: kind, available: availableMemory()) {
            thumbnail = try await sealer.makeThumbnail(
                of: source, named: name, kind: kind, for: id, with: ThumbnailCipher(vaultKey: try vaultKey()))
        }

        let cipher = ChunkCipher(key: try vaultKey().fileKey(for: id), fileID: id)
        let fileSystem = environment.fileSystem
        let store = folder.store(fileSystem)
        let staging = try store.makeStaging()
        do {
            let chunks = HandoffFolder.chunks(in: staging.directory)
            try fileSystem.createDirectory(chunks)
            let (layout, _) = try await sealer.seal(
                source, expecting: state, with: cipher, reporting: ImportReports(progress: progress, phase: phase)
            ) { sealed, index in try fileSystem.write(sealed, to: chunks.appending(path: String(index))) }
            let entry = CatalogEntry(
                id: id, parentID: nil, name: name, kind: kind, layout: layout, createdAt: time, modifiedAt: time,
                originalDate: originalDate)
            try finish(staging, entry: entry, thumbnail: thumbnail)
        } catch {
            store.discard(staging)
            throw error
        }
    }

    /// Makes the file durable and shows it to the app in one step.
    private func finish(_ staging: StagingArea, entry: CatalogEntry, thumbnail: Data?) throws {
        let fileSystem = environment.fileSystem
        let recordName = staging.directory.lastPathComponent
        let sealed = try CatalogCipher(vaultKey: try vaultKey()).seal(entry, recordName: recordName)
        if let thumbnail { try fileSystem.write(thumbnail, to: HandoffFolder.thumbnail(in: staging.directory)) }
        try fileSystem.write(sealed, to: HandoffFolder.entry(in: staging.directory))
        try fileSystem.flush(HandoffFolder.chunks(in: staging.directory))
        try fileSystem.flush(staging.directory)
        try Task.checkCancellation()
        let target = folder.ready.appending(path: recordName, directoryHint: .isDirectory)
        try key.withLock { key in
            guard key != nil else { throw StorageError.closed }
            try session.check()
            try fileSystem.move(staging.directory, to: target)
            do {
                try fileSystem.flush(folder.ready)
            } catch {
                try? fileSystem.remove(target)
                throw error
            }
            staging.unlock()
        }
    }

    /// Every new name is made durable, because the only copy of a file may soon be there.
    private func prepareFolder() throws {
        try VaultStore.createDirectories(container.absoluteURL, fileSystem: environment.fileSystem)
        try VaultStore.excludeFromBackup(container)
        try VaultStore.createDirectories(folder.ready.absoluteURL, fileSystem: environment.fileSystem)
    }

    private func vaultKey() throws -> VaultKey {
        guard let key = key.withLock({ $0 }) else { throw StorageError.closed }
        return key
    }
}

/// Decides whether making a thumbnail could cost the process its life. An extension may use much less memory than an
/// app, and a file without a thumbnail is better than none.
enum ThumbnailMemory {
    /// For the sealing that runs next and for what the system frameworks allocate.
    static let reserve = 48 << 20

    /// `nil` when the system sets no limit.
    static let available: @Sendable () -> Int? = {
        #if os(iOS)
        os_proc_available_memory()
        #else
        nil
        #endif
    }

    static func isEnough(for source: URL, kind: EntryKind, available: Int?) -> Bool {
        guard let available else { return true }
        return needed(for: source, kind: kind) <= available - reserve
    }

    /// An estimate on the safe side. A photo may have to be decoded whole, and then the bytes for each pixel depend on
    /// its format. See `docs/local-storage.md` for the measured values.
    static func needed(for source: URL, kind: EntryKind) -> Int {
        guard kind == .photo else { return 64 << 20 }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateWithURL(source as CFURL, options),
            let properties = CGImageSourceCopyPropertiesAtIndex(
                image, CGImageSourceGetPrimaryImageIndex(image), options) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return 0 }
        let (pixels, isTooLarge) = width.multipliedReportingOverflow(by: height)
        guard !isTooLarge, pixels < .max / 16 else { return .max }
        let type = CGImageSourceGetType(image).flatMap { UTType($0 as String) }
        switch type {
        case .jpeg?: return 4 * pixels
        case .png?: return ((properties[kCGImagePropertyDepth] as? Int ?? 16) > 8 ? 8 : 4) * pixels
        case .heic?, .heif?: return pixels + 8 * largestPart(properties, isHEIC: type == .heic, pixels: pixels)
        default: return 8 * pixels
        }
    }

    /// The pixels of a HEIF picture that are decoded at once. A photo of an iPhone has parts of 512 × 512, but the format
    /// also allows a picture in one piece.
    private static func largestPart(_ properties: [CFString: Any], isHEIC: Bool, pixels: Int) -> Int {
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        guard let width = tiff?[kCGImagePropertyTIFFTileWidth] as? Int,
            let height = tiff?[kCGImagePropertyTIFFTileLength] as? Int
            // A HEIC photo of 49 megapixels took less than 20 MB on an iPhone.
        else { return isHEIC ? 0 : pixels }
        let (part, isTooLarge) = width.multipliedReportingOverflow(by: height)
        return isTooLarge ? pixels : min(max(part, 0), pixels)
    }
}
