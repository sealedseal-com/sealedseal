import Foundation
import Photos
import Synchronization

/// The real library. Nothing here runs before the user has chosen to delete the originals.
struct SystemPhotoLibrary: PhotoLibrary {
    func requestAccess() async -> PhotoAccess {
        switch await PHPhotoLibrary.requestAuthorization(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        default: .refused
        }
    }

    @concurrent func photos(_ identifiers: Set<String>) async -> [String: LibraryPhoto] {
        var found: [String: LibraryPhoto] = [:]
        for asset in Self.assets(identifiers) { found[asset.localIdentifier] = Self.describe(asset) }
        return found
    }

    @concurrent func readOriginal(
        _ identifier: String, onDownload: @escaping @Sendable () -> Void,
        receive: @escaping @Sendable (Data) async throws -> Void
    ) async throws {
        guard let asset = Self.assets([identifier]).first,
            let resource = PHAssetResource.assetResources(for: asset).first(where: { Self.part($0.type) == .original })
        else { throw VaultError.sourceUnreadable }
        let options = PHAssetResourceRequestOptions()
        // With the optimized storage of iCloud Photos the original may already be gone from the device.
        options.isNetworkAccessAllowed = true
        let downloaded = Mutex(0.0)
        options.progressHandler = { part in
            let isMoving = downloaded.withLock { last in
                defer { last = max(last, part) }
                return part > last
            }
            if isMoving { onDownload() }
        }

        let (parts, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        // The handler waits on a thread of Photos until its part is used, so the next one does not come.
        let used = DispatchSemaphore(value: 0)
        let hasEnded = Mutex(false)
        let request = PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
            guard !hasEnded.withLock({ $0 }) else { return }
            continuation.yield(data)
            used.wait()
        } completionHandler: { error in
            // The error of the system may say something about the item.
            continuation.finish(throwing: error == nil ? nil : VaultError.sourceUnreadable)
        }
        defer {
            hasEnded.withLock { $0 = true }
            used.signal()
            PHAssetResourceManager.default().cancelDataRequest(request)
        }
        for try await part in parts {
            try await receive(part)
            used.signal()
        }
        // A cancellation ends the stream as if everything had come.
        try Task.checkCancellation()
    }

    func delete(_ identifiers: Set<String>) async throws {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(Self.assets(identifiers) as NSArray)
            }
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw CancellationError()
        }
    }

    private static func assets(_ identifiers: Set<String>) -> [PHAsset] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
        return (0..<result.count).map(result.object)
    }

    private static func describe(_ asset: PHAsset) -> LibraryPhoto {
        LibraryPhoto(
            parts: PHAssetResource.assetResources(for: asset).map { part($0.type) },
            isLivePhoto: asset.mediaSubtypes.contains(.photoLive), isEdited: asset.hasAdjustments,
            isInBurst: asset.representsBurst || asset.burstIdentifier != nil,
            canBeDeleted: asset.sourceType == .typeUserLibrary && asset.canPerform(.delete),
            modifiedAt: asset.modificationDate)
    }

    static func part(_ type: PHAssetResourceType) -> LibraryPhoto.Part {
        switch type {
        case .photo, .video: .original
        case .pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo: .pairedVideo
        case .fullSizePhoto, .fullSizeVideo, .adjustmentData, .adjustmentBasePhoto, .adjustmentBaseVideo: .edit
        case .alternatePhoto: .alternate
        default: .other
        }
    }
}
