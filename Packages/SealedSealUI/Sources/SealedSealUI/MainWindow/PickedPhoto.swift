import Foundation
import Photos
import SealedSealCore
import SealedSealDelivery
import Synchronization
import UniformTypeIdentifiers
import os

/// An item chosen in the picker of Photos, which needs no permission for the library.
///
/// The system gives its file in place, or makes a copy that exists only until the import ends. The app never makes, moves
/// or keeps such a copy; see section 5 of the specification.
struct PickedPhoto: PhotoToImport {
    /// Less must not stay free because of the copy. Nobody tells the size of an item before it arrives.
    static let reserve: Int64 = 500_000_000

    /// It may be used from any thread, but is not marked so.
    private nonisolated(unsafe) let provider: NSItemProvider
    /// `nil` when there is nothing the app could store.
    private let type: UTType?
    let identifier: String?
    private let freeBytes: @Sendable () -> Int64?
    private let pause: @Sendable () async throws -> Void

    /// Tests replace the free space and the pause between two looks at it.
    init(
        _ provider: NSItemProvider, identifier: String? = nil,
        freeBytes: @escaping @Sendable () -> Int64? = ReadableCopies.standard.freeBytes,
        pause: (@Sendable () async throws -> Void)? = nil
    ) {
        self.provider = provider
        self.identifier = identifier
        self.freeBytes = freeBytes
        self.pause = pause ?? { try await Task.sleep(for: .seconds(1)) }
        type = Self.originalType(of: provider.registeredContentTypes)
    }

    /// The first one is the closest to the original. A Live Photo is stored as its still photo.
    static func originalType(of types: [UTType]) -> UTType? {
        types.first { $0.conforms(to: .image) } ?? types.first { $0.conforms(to: .audiovisualContent) }
    }

    var name: String { suggestedName ?? Self.title(isVideo ? .video : .photo) }

    var isLivePhoto: Bool {
        provider.registeredContentTypes.contains { $0.conforms(to: .livePhoto) || $0.identifier.contains("live-photo") }
    }

    private var isVideo: Bool { type?.conforms(to: .audiovisualContent) == true }

    private var suggestedName: String? {
        provider.suggestedName.flatMap { DeliveredName.isTemporary($0) ? nil : $0 }
    }

    private static func title(_ kind: EntryKind?) -> String {
        String(localized: kind == .video ? .mainWindow("Video") : .mainWindow("Photo"))
    }

    /// The name of the delivered file is not used, because it may be one of the system.
    func savedName(delivered: URL, on date: Date = .now) -> String {
        DeliveredName.name(
            suggested: suggestedName, typeExtension: type?.preferredFilenameExtension, delivered: delivered,
            usesOriginal: false, on: date, title: Self.title)
    }

    func store(
        in service: any VaultService, folder: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry {
        guard let type else { throw VaultError.notARegularFile }
        let hasReserve = freeBytes().map { $0 >= Self.reserve } ?? true
        // A photo is small, so it may use what is left.
        guard hasReserve || !isVideo else { throw VaultError.diskFull }

        let stored = Mutex<CatalogEntry?>(nil)
        let delivery = FileDelivery { url in
            let name = savedName(delivered: url)
            let entry = try await service.importFile(at: url, named: name, into: folder, progress: progress)
            stored.withLock { $0 = entry }
        }
        let watch = Task { if hasReserve { try await keepReserve(during: delivery) } }
        defer { watch.cancel() }
        try await delivery.run { part in
            // An item that is on the device comes at once.
            if let part, part > 0, part < 1 { progress(.downloading(part)) }
        } load: { delivery in
            provider.loadInPlaceFileRepresentation(forTypeIdentifier: type.identifier) { url, isInPlace, error in
                watch.cancel()
                if url != nil {
                    // For the manual test. Nothing about the item itself may be here.
                    Logger(subsystem: "com.sealedseal.app", category: "Photos")
                        .notice("Delivered in place: \(isInPlace, privacy: .public)")
                }
                delivery.deliver(url, problem: Self.problem(error))
            }
        }
        guard let entry = stored.withLock({ $0 }) else { throw VaultError.sourceUnreadable }
        return entry
    }

    /// The system could otherwise fill the whole disk with its copy.
    private func keepReserve(during delivery: FileDelivery) async throws {
        while true {
            try await pause()
            try Task.checkCancellation()
            if let free = freeBytes(), free < Self.reserve { return delivery.stopWaiting(with: VaultError.diskFull) }
        }
    }

    /// The error of the system can contain the path, so only its reason goes further.
    static func problem(_ error: (any Error)?) -> VaultError {
        var next = error as NSError?
        while let error = next {
            switch (error.domain, error.code) {
            case (NSPOSIXErrorDomain, Int(ENOSPC)), (NSCocoaErrorDomain, CocoaError.fileWriteOutOfSpace.rawValue),
                (PHPhotosErrorDomain, PHPhotosError.notEnoughSpace.rawValue):
                return .diskFull
            case (NSURLErrorDomain, _), (PHPhotosErrorDomain, PHPhotosError.networkAccessRequired.rawValue),
                (PHPhotosErrorDomain, PHPhotosError.networkError.rawValue):
                return .sourceDownloadFailed
            default: next = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return .sourceUnreadable
    }

    /// Removes copies the system has left in the directory for temporary files because the app ended during an import.
    ///
    /// Only what `NSItemProvider` has made, which its name says for certain. Call it only when the app starts, and only
    /// where no other app uses the same directory.
    static func removeLeftovers(in directory: URL = FileManager.default.temporaryDirectory) {
        for folder in [directory, directory.appending(path: "TemporaryItems", directoryHint: .isDirectory)] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where DeliveredName.isTemporary(name) {
                try? FileManager.default.removeItem(at: folder.appending(path: name))
            }
        }
    }
}

#if os(iOS)
import PhotosUI
import SwiftUI

/// The picker of the system. It runs in its own process, so the app learns only about what the user has chosen.
struct PhotosPickerView: UIViewControllerRepresentable {
    /// Gets nothing after a cancel.
    let onFinish: ([PickedPhoto]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        // With the library the results have identifiers, still without a permission.
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.selectionLimit = 0
        configuration.filter = .any(of: [.images, .videos])
        // The original format, not a converted one.
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {
        context.coordinator.onFinish = onFinish
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish) }

    final class Coordinator: PHPickerViewControllerDelegate {
        var onFinish: ([PickedPhoto]) -> Void

        init(_ onFinish: @escaping ([PickedPhoto]) -> Void) { self.onFinish = onFinish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            onFinish(results.map { PickedPhoto($0.itemProvider, identifier: $0.assetIdentifier) })
        }
    }
}

/// What the app has to do about Photos when it starts.
public enum PhotosImport {
    /// Call it before anything else.
    public static func removeLeftovers() { PickedPhoto.removeLeftovers() }
}
#endif
