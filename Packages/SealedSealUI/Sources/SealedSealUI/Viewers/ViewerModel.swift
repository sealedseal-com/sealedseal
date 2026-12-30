import CoreGraphics
import Foundation
import Observation
import SealedSealCore

/// The state of an open viewer. The only owner of the decrypted content, so that `close()` releases it.
@MainActor @Observable
public final class ViewerModel {
    enum Content {
        case loading
        case photo(CGImage)
        case pdf(PDFViewerModel)
        case text(String)
        case video(VideoPlayerModel)
        case failed(ViewerProblem)
        case closed
    }

    public private(set) var entry: CatalogEntry
    private(set) var content = Content.loading
    var zoom = PhotoZoom()
    var isFullScreen = false

    let folderName: String?
    @ObservationIgnored private let photos: [CatalogEntry]
    @ObservationIgnored private let service: any VaultService
    @ObservationIgnored private let onClose: () -> Void
    @ObservationIgnored private let onLocked: () -> Void
    @ObservationIgnored private var loading: Task<DecodedContent, any Error>?
    @ObservationIgnored private var loadNumber = 0

    /// - Parameters:
    ///   - entry: The file to show, never a folder.
    ///   - folderItems: The items of the folder in the order they are shown, for paging through its photos.
    ///   - folderName: Shown on the button back; `nil` at the top level.
    ///   - onClose: The user leaves the viewer or its view disappears; the content is already released.
    ///   - onLocked: The vault turned out to be locked; the content is already released.
    public init(
        service: any VaultService, entry: CatalogEntry, folderItems: [CatalogEntry], folderName: String?,
        onClose: @escaping () -> Void, onLocked: @escaping () -> Void
    ) {
        self.service = service
        self.entry = entry
        self.folderName = folderName
        self.onClose = onClose
        self.onLocked = onLocked
        photos = entry.kind == .photo ? folderItems.filter { $0.kind == .photo } : []
    }

    /// Reads and decodes the current file. A newer load or `close()` replaces a running one.
    public func load() async {
        if case .closed = content { return }
        loading?.cancel()
        loadNumber += 1
        let number = loadNumber
        content = .loading
        zoom = PhotoZoom()
        let task = Task { [entry, service] in try await DecodedContent.load(entry, from: service) }
        loading = task
        let result = await task.result
        guard number == loadNumber else { return }
        loading = nil
        switch result {
        case .success(.photo(let image)): content = .photo(image)
        case .success(.pdf(let document)): content = .pdf(PDFViewerModel(document: document))
        case .success(.text(let text)): content = .text(text)
        case .success(.video(let reader)):
            content = .video(
                VideoPlayerModel(reader: reader) { [weak self] error in
                    guard let self, number == self.loadNumber else { return }
                    self.fail(error)
                })
        case .failure(let error): fail(error)
        }
    }

    private func fail(_ error: any Error) {
        // Reports only the first error of a video: the player fails again because of it.
        close()
        if error as? VaultError == .locked { return onLocked() }
        // An unknown error must not show its own text, which could contain a name.
        let vaultError = error as? VaultError ?? .storage(code: 0)
        content = .failed(error as? ViewerProblem ?? .vault(vaultError))
    }

    /// Whether a video really plays now: not paused, waiting for data or at the end.
    var isVideoRunning: Bool {
        if case .video(let video) = content { video.isRunning } else { false }
    }

    /// Stops a video; the content stays open.
    func pause() {
        if case .video(let video) = content { video.pause() }
    }

    /// Releases the decrypted content for good.
    public func close() {
        loadNumber += 1
        loading?.cancel()
        loading = nil
        switch content {
        case .pdf(let pdf): pdf.close()
        case .video(let video): video.close()
        default: break
        }
        content = .closed
        // The way back must be visible again, for example above an error message.
        isFullScreen = false
    }

    /// Called also when the view disappears, which includes locking the vault and closing the window.
    func leave() {
        close()
        onClose()
    }

    // MARK: Paging through photos

    /// The position among the photos of the folder, from 0.
    var photoIndex: Int? { photos.firstIndex { $0.id == entry.id } }
    var photoCount: Int { photos.count }

    func canShowPhoto(by offset: Int) -> Bool {
        photoIndex.map { photos.indices.contains($0 + offset) } ?? false
    }

    func showPhoto(by offset: Int) async {
        guard let index = photoIndex, canShowPhoto(by: offset) else { return }
        if case .closed = content { return }
        entry = photos[index + offset]
        await load()
    }
}

/// How large a photo is shown, in points per pixel.
struct PhotoZoom: Equatable {
    static let maximum: CGFloat = 8
    static let step: CGFloat = 1.5

    /// `nil` fits the photo into the window, also after the window changes its size.
    private(set) var chosen: CGFloat?

    /// A small photo is not enlarged.
    static func fit(_ image: CGSize, in window: CGSize) -> CGFloat {
        max(min(window.width / image.width, window.height / image.height, 1), 0.001)
    }

    func scale(fit: CGFloat) -> CGFloat { chosen ?? fit }

    mutating func change(by factor: CGFloat, fit: CGFloat, displayScale: CGFloat = 1) {
        set(scale(fit: fit) * factor, fit: fit, displayScale: displayScale)
    }

    /// Zooming out ends at the size of the window, or at the actual pixels of the photo when they are smaller.
    /// Reaching the size of the window fits the photo again.
    mutating func set(_ scale: CGFloat, fit: CGFloat, displayScale: CGFloat = 1) {
        let scale = min(max(scale, min(fit, 1 / displayScale)), Self.maximum)
        chosen = scale == fit ? nil : scale
    }

    /// One pixel of the photo on one pixel of the display, even when that is smaller than the photo in the window.
    mutating func toggleActualPixels(displayScale: CGFloat) {
        chosen = chosen == nil ? 1 / displayScale : nil
    }

    mutating func reset() { chosen = nil }
}
