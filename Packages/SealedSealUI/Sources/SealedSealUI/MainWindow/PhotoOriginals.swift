import Foundation
import SealedSealCore

/// The library of Photos, replaceable in tests. Its identifiers stay only in memory.
protocol PhotoLibrary: Sendable {
    /// Asks the user when they have not decided yet.
    func requestAccess() async -> PhotoAccess
    /// What the library knows about these items. What it does not find is missing.
    func photos(_ identifiers: Set<String>) async -> [String: LibraryPhoto]
    /// Passes the original in parts and in order. The next part comes only after `receive` has ended, so that a large
    /// video does not fill the memory. An error of `receive` ends the reading.
    /// `onDownload` is called from any thread whenever a download from iCloud moves forward.
    func readOriginal(
        _ identifier: String, onDownload: @escaping @Sendable () -> Void,
        receive: @escaping @Sendable (Data) async throws -> Void
    ) async throws
    /// The system asks the user first. Throws `CancellationError` when they refuse.
    func delete(_ identifiers: Set<String>) async throws
}

enum PhotoAccess: Sendable {
    case full, limited, refused
}

/// What decides whether the vault has everything of an item.
struct LibraryPhoto: Equatable, Sendable {
    enum Part: Sendable {
        /// The original photo or video.
        case original
        case pairedVideo
        /// A version after an edit, or the data about the edit.
        case edit
        /// The RAW next to a JPEG, or the other way round.
        case alternate
        case other
    }

    var parts: [Part] = [.original]
    var isLivePhoto = false
    var isEdited = false
    var isInBurst = false
    var canBeDeleted = true
    var modifiedAt: Date?

    /// `nil` when the original is everything there is. Whatever is not known for certain is a reason.
    var reasonToKeep: PhotoKeepReason? {
        if isInBurst { return .burst }
        if isLivePhoto || parts.contains(.pairedVideo) { return .livePhoto }
        if isEdited || parts.contains(.edit) { return .edited }
        if parts.contains(.alternate) { return .rawPair }
        if parts != [.original] { return .otherParts }
        return canBeDeleted ? nil : .notDeletable
    }
}

/// Why an original stays in Photos.
enum PhotoKeepReason: Sendable, CaseIterable {
    case notFound, livePhoto, edited, rawPair, burst, otherParts, different, notCompared, notDeletable
}

/// An item from Photos that is safely in the vault.
struct StoredPhoto: Sendable {
    let id: FileID
    let name: String
    /// `nil` when the system did not tell it.
    let identifier: String?
    let isLivePhoto: Bool

    /// What is known without the library.
    var reasonToKeep: PhotoKeepReason? { isLivePhoto ? .livePhoto : identifier == nil ? .notFound : nil }
}

struct KeptPhoto: Equatable, Sendable {
    let name: String
    let reason: PhotoKeepReason
}

/// How far the question about the originals in Photos is.
enum PhotoDeletion: Equatable, Sendable {
    enum Problem: Sendable, CaseIterable {
        case refusedAccess, limitedAccess, cancelled, failed
    }

    case asking
    case checking
    case finished(deleted: Int, kept: [KeptPhoto], problem: Problem?)
}

extension ImportOutcome {
    /// Those that may be deleted once the library confirms it.
    var photosToOffer: [StoredPhoto] { photos.filter { $0.reasonToKeep == nil } }

    var photosKeptFromStart: [KeptPhoto] {
        photos.compactMap { photo in photo.reasonToKeep.map { KeptPhoto(name: photo.name, reason: $0) } }
    }
}

extension VaultBrowser {
    var isPhotoCheckRunning: Bool { importOutcome?.photoDeletion == .checking }

    /// Deletes from Photos the originals that the vault has whole, after a check of each. Everything else stays, and the
    /// result says why. `keepOriginals` and a lock end the check and nothing is deleted.
    func deletePhotoOriginals() async {
        guard let outcome = importOutcome, outcome.photoDeletion == .asking else { return }
        importOutcome?.photoDeletion = .checking
        let task = Task { [weak self, photoLibrary, service] in
            let result = await outcome.deletePhotos(from: photoLibrary, storedIn: service) {
                // A report may come after the end.
                if self?.isPhotoCheckRunning == true { self?.onPhotoCheckProgress() }
            }
            guard !Task.isCancelled else { return }
            self?.importOutcome?.photoDeletion = result
            self?.onPhotoCheckProgress()
        }
        photoCheck = task
        await task.value
    }
}

extension ImportOutcome {
    @concurrent func deletePhotos(
        from library: any PhotoLibrary, storedIn service: any VaultService,
        onProgress: @escaping @MainActor @Sendable () -> Void
    ) async -> PhotoDeletion {
        var kept = photosKeptFromStart
        func finished(_ deleted: Int = 0, _ problem: PhotoDeletion.Problem? = nil) -> PhotoDeletion {
            .finished(deleted: deleted, kept: kept, problem: problem)
        }
        switch await library.requestAccess() {
        case .full: break
        case .limited: return finished(0, .limitedAccess)
        case .refused: return finished(0, .refusedAccess)
        }

        let offered = photosToOffer
        let found = await library.photos(Set(offered.compactMap(\.identifier)))
        var checked: [(photo: StoredPhoto, identifier: String)] = []
        for photo in offered {
            guard !Task.isCancelled else { return finished(0, .cancelled) }
            guard let identifier = photo.identifier, let original = found[identifier] else {
                kept.append(KeptPhoto(name: photo.name, reason: .notFound))
                continue
            }
            var reason = original.reasonToKeep
            if reason == nil {
                reason = await difference(
                    of: photo, from: identifier, in: library, service, onProgress: onProgress)
            }
            if let reason {
                kept.append(KeptPhoto(name: photo.name, reason: reason))
            } else {
                checked.append((photo, identifier))
            }
        }
        // The comparison may have taken long and the user could edit the photo meanwhile.
        let now = await library.photos(Set(checked.map(\.identifier)))
        for (photo, identifier) in checked where now[identifier] != found[identifier] {
            kept.append(KeptPhoto(name: photo.name, reason: .different))
        }
        let identifiers = Set(checked.map(\.identifier)).filter { now[$0] == found[$0] }
        guard !Task.isCancelled else { return finished(0, .cancelled) }
        guard !identifiers.isEmpty else { return finished() }
        do {
            try await library.delete(identifiers)
            return finished(identifiers.count)
        } catch {
            return finished(0, error is CancellationError ? .cancelled : .failed)
        }
    }

    /// Compares every byte of the original with what the vault gives back. The picker may have handed over another
    /// version, for example without the place, and only this tells it for certain.
    private func difference(
        of photo: StoredPhoto, from identifier: String, in library: any PhotoLibrary, _ service: any VaultService,
        onProgress: @escaping @MainActor @Sendable () -> Void
    ) async -> PhotoKeepReason? {
        do {
            let comparison = Comparison(with: try await service.openContent(photo.id))
            let onDownload: @Sendable () -> Void = { Task { await onProgress() } }
            try await library.readOriginal(identifier, onDownload: onDownload) { part in
                try await comparison.add(part)
                await onProgress()
            }
            return await comparison.isWhole ? nil : .different
        } catch is Comparison.Difference {
            return .different
        } catch {
            return .notCompared
        }
    }
}

private actor Comparison {
    struct Difference: Error {}

    private static let step: Int64 = 4_000_000
    private let stored: any ContentReader
    private var offset: Int64 = 0

    init(with stored: any ContentReader) { self.stored = stored }

    var isWhole: Bool { offset == stored.length }

    func add(_ part: Data) async throws {
        var rest = part[...]
        while !rest.isEmpty {
            try Task.checkCancellation()
            let piece = rest.prefix(Int(Self.step))
            let end = offset + Int64(piece.count)
            guard end <= stored.length, try await stored.read(offset..<end) == piece else { throw Difference() }
            offset = end
            rest = rest.dropFirst(piece.count)
        }
    }
}
