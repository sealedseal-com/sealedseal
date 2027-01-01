import CoreGraphics
import Foundation
import Observation
import SealedSealCore

/// The state of an open viewer. The only owner of the decrypted content, so that `close()` releases it.
@MainActor @Observable
public final class ViewerModel {
    enum Content {
        case loading
        case photo(DecodedPhoto)
        case pdf(PDFViewerModel)
        case text(String)
        case video(VideoPlayerModel)
        /// The file is only stored; nothing of it was read.
        case noPreview
        case failed(ViewerProblem)
        case closed
    }

    public private(set) var entry: CatalogEntry
    private(set) var content = Content.loading
    var zoom = PhotoZoom()
    /// Only the content, without the header. Always starts without the controls over it.
    var isFullScreen = false { didSet { controls.isFullScreen = isFullScreen } }
    let photoControls = FullScreenControls()
    var controls: FullScreenControls {
        if case .video(let video) = content { video.controls } else { photoControls }
    }
    #if os(macOS)
    @ObservationIgnored private(set) lazy var fullScreenWindow = FullScreenWindow(viewer: self)
    #endif
    /// `nil` until it is known and in a vault that does not synchronize.
    private(set) var status: ItemStatus?
    private(set) var modeChoice: ModeChoice?
    /// Why the content could not be removed from this device.
    var refusal: VaultError?
    enum ThumbnailNotice { case saved, failed, folderSaved, folderFailed }
    /// Shown for a short while after `useAsThumbnail()` and `useAsFolderPicture()`.
    private(set) var thumbnailNotice: ThumbnailNotice?
    private var isMakingThumbnail = false
    private var isInTrash = false
    /// The folder the file lies in, `nil` at the top level.
    private var folder: FileID?
    @ObservationIgnored var noticeDuration = Duration.seconds(2)
    @ObservationIgnored private var noticeEnd: Task<Void, Never>?

    var photo: DecodedPhoto? {
        if case .photo(let photo) = content { photo } else { nil }
    }
    /// Photos decoded ahead for swiping: at most one on each side, and the open one if it was a neighbour before.
    private(set) var prepared: [FileID: DecodedPhoto] = [:]
    /// Only iPhone and iPad have swiping.
    @ObservationIgnored var preparesNeighbors = false
    @ObservationIgnored private(set) var preparing: Task<Void, Never>?

    let folderName: String?
    @ObservationIgnored private let photos: [CatalogEntry]
    @ObservationIgnored private let service: any VaultService
    @ObservationIgnored private let onClose: () -> Void
    @ObservationIgnored private let onLocked: () -> Void
    @ObservationIgnored private let onDeleted: () -> Void
    @ObservationIgnored private let onThumbnailChange: () -> Void
    @ObservationIgnored private let isSharing: @MainActor () -> Bool
    @ObservationIgnored private let playbackSession: (any PlaybackSession)?
    @ObservationIgnored private var loading: Task<DecodedContent, any Error>?
    @ObservationIgnored private var loadNumber = 0

    /// - Parameters:
    ///   - entry: The file to show, never a folder.
    ///   - folderItems: The items of the folder in the order they are shown, for paging through its photos.
    ///   - folderName: Shown on the button back; `nil` at the top level.
    ///   - onClose: The user leaves the viewer or its view disappears; the content is already released.
    ///   - onLocked: The vault turned out to be locked; the content is already released.
    ///   - onDeleted: The file is no longer in the vault; the content is already released.
    ///   - onThumbnailChange: The file has another thumbnail, or its folder another picture.
    ///   - isSharing: Whether the picture or sound leaves the device right now; asked before a video starts.
    init(
        service: any VaultService, entry: CatalogEntry, folderItems: [CatalogEntry], folderName: String?,
        onClose: @escaping () -> Void, onLocked: @escaping () -> Void, onDeleted: @escaping () -> Void = {},
        isSharing: @escaping @MainActor () -> Bool = { false },
        playbackSession: (any PlaybackSession)? = PlaybackSessions.system(),
        onThumbnailChange: @escaping () -> Void = {}
    ) {
        self.service = service
        self.entry = entry
        self.folderName = folderName
        self.onClose = onClose
        self.onLocked = onLocked
        self.onDeleted = onDeleted
        self.onThumbnailChange = onThumbnailChange
        self.isSharing = isSharing
        self.playbackSession = playbackSession
        photos = entry.kind == .photo ? folderItems.filter { $0.kind == .photo } : []
        photoControls.isPlaying = true
    }

    /// Reads and decodes the current file. A newer load or `close()` replaces a running one.
    public func load() async {
        if isClosed { return }
        loading?.cancel()
        preparing?.cancel()
        loadNumber += 1
        let number = loadNumber
        let kept = [entry.id] + neighbors
        prepared = prepared.filter { kept.contains($0.key) }
        let ready = prepared[entry.id]
        content = ready.map { .photo($0) } ?? .loading
        (status, modeChoice, refusal) = (nil, nil, nil)
        folder = entry.parentID
        zoom = PhotoZoom()
        if ready?.isAtItsBest != true {
            guard await read(number) else { return }
        }
        // An error closes the viewer, except for a photo.
        if preparesNeighbors, number == loadNumber { preparing = Task { await prepareNeighbors(number) } }
        await refresh()
    }

    /// Returns `false` when something newer replaced it.
    private func read(_ number: Int) async -> Bool {
        let task = Task { [entry, service] in try await DecodedContent.load(entry, from: service) }
        loading = task
        let result = await task.result
        guard number == loadNumber else { return false }
        loading = nil
        switch result {
        case .success(.photo(let photo)): content = .photo(photo)
        case .success(.pdf(let document)): content = .pdf(PDFViewerModel(document: document))
        case .success(.text(let text)): content = .text(text)
        case .success(.video(let reader)):
            content = .video(
                VideoPlayerModel(reader: reader, session: playbackSession, isSharing: isSharing) { [weak self] error in
                    guard let self, number == self.loadNumber else { return }
                    self.fail(error)
                })
            controls.isFullScreen = isFullScreen
        case .success(.noPreview): content = .noPreview
        case .failure(let error): fail(error)
        }
        return true
    }

    /// Only photos that are on this device: nothing is downloaded for a swipe that may never come.
    private func prepareNeighbors(_ number: Int) async {
        for id in neighbors where prepared[id] == nil {
            guard let status = try? await service.status(of: id), status.state.isWholeOnDevice else { continue }
            guard number == loadNumber else { return }
            // A photo that cannot be prepared says why when it is opened.
            let result = try? await DecodedContent.neighbor(id, from: service)
            guard number == loadNumber else { return }
            if case .photo(let photo) = result { prepared[id] = photo }
        }
    }

    /// Asks whether the file still exists and where its content is. Called also after a change from another device.
    func refresh() async {
        let id = entry.id
        guard isShowing(id) else { return }
        do {
            // Also with a folder above it.
            let path = try await service.path(to: id)
            let items = try await [service.item(id)] + path
            let isInTrash = items.contains { $0.trashedAt != nil }
            var newStatus: ItemStatus?
            var folderName: String?
            if try await service.isSynchronized() {
                newStatus = try await service.status(of: id)
                if case .folder(let folder) = newStatus?.source { folderName = try? await service.item(folder).name }
            }
            guard isShowing(id) else { return }
            self.isInTrash = isInTrash
            folder = path.last?.id
            status = newStatus
            modeChoice = newStatus.flatMap { ModeChoice([(entry.kind, $0)]) { _ in folderName } }
        } catch {
            guard isShowing(id), let error = error as? VaultError else { return }
            guard [.itemNotFound, .locked].contains(error) else { return }
            close()
            if error == .locked { onLocked() } else { onDeleted() }
        }
    }

    private var isClosed: Bool {
        if case .closed = content { true } else { false }
    }

    private func isShowing(_ id: FileID) -> Bool { !isClosed && entry.id == id }

    func setMode(_ mode: StorageMode) async {
        await change { [service] id in try await service.setMode(mode, of: id) }
    }

    /// Only this once. The content goes when the viewer closes; when it cannot, `refusal` says why.
    func removeFromDevice() async {
        await change { [service] id in _ = try await service.removeFromDevice(id) }
    }

    var canUseAsThumbnail: Bool {
        guard case .video(let video) = content else { return false }
        return video.canTakeFrame && !isMakingThumbnail && !isInTrash
    }

    /// Makes the thumbnail of the video from the frame that is shown now.
    func useAsThumbnail() async {
        guard canUseAsThumbnail else { return }
        let id = entry.id
        await useShownPicture(.saved, .failed) { [service] in try await service.setThumbnail($0, of: id) }
    }

    /// Whether the file lies in a folder that could show it.
    var offersFolderPicture: Bool {
        switch content {
        case .photo, .video: folder != nil
        default: false
        }
    }

    var canUseAsFolderPicture: Bool {
        guard offersFolderPicture, !isMakingThumbnail, !isInTrash else { return false }
        return if case .video(let video) = content { video.canTakeFrame } else { true }
    }

    /// Makes the picture of the folder from the photo, or from the frame of the video that is shown now.
    func useAsFolderPicture() async {
        guard canUseAsFolderPicture, let folder else { return }
        await useShownPicture(.folderSaved, .folderFailed) { [service] in
            try await service.setPicture($0, ofFolder: folder)
        }
    }

    private func useShownPicture(
        _ saved: ThumbnailNotice, _ failed: ThumbnailNotice, _ save: (CGImage) async throws -> Void
    ) async {
        isMakingThumbnail = true
        defer { isMakingThumbnail = false }
        let id = entry.id
        var picture = photo?.image
        if case .video(let video) = content { picture = await video.shownFrame() }
        guard isShowing(id) else { return }
        guard let picture else { return show(failed) }
        do {
            try await save(picture)
            onThumbnailChange()
            if isShowing(id) { show(saved) }
        } catch {
            await change { _ in throw error }
            if isShowing(id), refusal == nil { show(failed) }
        }
    }

    private func show(_ notice: ThumbnailNotice) {
        thumbnailNotice = notice
        noticeEnd?.cancel()
        noticeEnd = Task { [weak self, noticeDuration] in
            try? await Task.sleep(for: noticeDuration)
            if !Task.isCancelled { self?.thumbnailNotice = nil }
        }
    }

    private func change(_ action: (FileID) async throws -> Void) async {
        let id = entry.id
        do { try await action(id) } catch {
            let error = VaultError(error)
            // `refresh` deals with these two.
            if isShowing(id), ![.itemNotFound, .locked].contains(error) { refusal = error }
        }
        if isShowing(id) { await refresh() }
    }

    private func fail(_ error: any Error) {
        let isLocked = error as? VaultError == .locked
        // Reports only the first error of a video: the player fails again because of it. A photo has nothing to stop,
        // and its neighbours and the full screen stay for the swipe past it.
        if isLocked || entry.kind != .photo { close() }
        if isLocked { return onLocked() }
        // An unknown error must not show its own text, which could contain a name.
        let vaultError = error as? VaultError ?? .storage(code: 0)
        content = .failed(error as? ViewerProblem ?? .vault(vaultError))
        // A video fails only when it reads on, long after the load.
        if vaultError == .itemNotFound { Task { await refresh() } }
    }

    /// Whether a video really plays now: not paused, waiting for data or at the end.
    var isVideoRunning: Bool {
        if case .video(let video) = content { video.isRunning } else { false }
    }

    /// Stops a video when the content is covered; it stays open.
    func pause() {
        if case .video(let video) = content { video.suspend() }
    }

    /// Leaving is always possible.
    var canToggleFullScreen: Bool {
        switch content {
        case .photo: true
        case .video(let video): isFullScreen || video.isReady || video.isStuck
        default: isFullScreen
        }
    }

    /// On the Mac together with the window.
    func toggleFullScreen() {
        #if os(macOS)
        fullScreenWindow.toggle()
        #else
        isFullScreen.toggle()
        #endif
    }

    /// Releases the decrypted content for good.
    public func close() {
        loadNumber += 1
        loading?.cancel()
        loading = nil
        preparing?.cancel()
        prepared = [:]
        // The way back must be visible again, for example above an error message, and so must the pointer.
        isFullScreen = false
        switch content {
        case .pdf(let pdf): pdf.close()
        case .video(let video): video.close()
        default: break
        }
        content = .closed
        (status, modeChoice, refusal) = (nil, nil, nil)
        noticeEnd?.cancel()
        thumbnailNotice = nil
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

    private var neighbors: [FileID] { [1, -1].compactMap { photo(by: $0)?.id } }

    func photo(by offset: Int) -> CatalogEntry? {
        guard let index = photoIndex, photos.indices.contains(index + offset) else { return nil }
        return photos[index + offset]
    }

    func canShowPhoto(by offset: Int) -> Bool { photo(by: offset) != nil }

    func showPhoto(by offset: Int) async {
        guard let photo = photo(by: offset), !isClosed else { return }
        entry = photo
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

    /// The double tap. Always larger than in the window, which the actual pixels of a small photo are not.
    mutating func toggleCloseUp(fit: CGFloat, displayScale: CGFloat) {
        chosen = chosen == nil ? min(max(1 / displayScale, 2 * fit), Self.maximum) : nil
    }

    /// Larger than in the window, so that dragging moves the photo.
    func isCloseUp(fit: CGFloat) -> Bool { scale(fit: fit) > fit }

    mutating func reset() { chosen = nil }
}

/// What a finger that moves sideways over a photo does.
struct PhotoSwipe {
    let width: CGFloat
    let hasPrevious: Bool
    let hasNext: Bool
    let isCloseUp: Bool

    /// How far the photo moves with the finger; at the ends only partly.
    func offset(_ translation: CGFloat) -> CGFloat {
        guard !isCloseUp else { return 0 }
        return (translation > 0 ? hasPrevious : hasNext) ? translation : translation / 3
    }

    /// Which photo comes when the finger leaves: -1, 0 or 1. `predicted` is where its speed would take it.
    func step(translation: CGFloat, predicted: CGFloat) -> Int {
        // A finger that turned back leaves the photo where it was.
        guard !isCloseUp, translation * predicted > 0, abs(predicted) > width / 2 else { return 0 }
        return translation > 0 ? (hasPrevious ? -1 : 0) : (hasNext ? 1 : 0)
    }
}

extension ItemState {
    /// Reading such a file downloads nothing.
    fileprivate var isWholeOnDevice: Bool {
        switch self {
        case .uploading, .waitingForUpload, .waitingForWiFi, .finishing, .onlyOnThisDevice, .onDevice: true
        case .missing, .notUploadedYet, .uploadingElsewhere, .downloading, .partial, .inCloudOnly: false
        }
    }
}
