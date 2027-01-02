import Foundation
import Observation
import SealedSealCore

/// What the main window shows on the right.
public enum VaultLocation: Hashable, Sendable {
    /// `nil` is the top level of the vault.
    case folder(FileID?)
    case trash
}

/// One row of the folder tree.
public struct FolderNode: Identifiable, Equatable, Sendable {
    public let entry: CatalogEntry
    /// The folder it is shown in; `entry.parentID` may name a folder that does not exist.
    public let parent: FileID?
    public let depth: Int
    public let itemCount: Int

    public var id: FileID { entry.id }
}

/// A problem to tell the user about.
public enum BrowserProblem: Equatable, Sendable {
    case vault(VaultError)
    /// These original files stayed where they were after an import.
    case originalsKept(count: Int)
    /// These files are not safely in iCloud, so they were not removed from this device.
    case filesStay(count: Int)
    /// Another device has deleted the file that was open in the viewer.
    case openFileDeleted
    /// These items are still in the trash after emptying it.
    case trashNotEmptied(count: Int, VaultError)
    /// These files from the share extension could not be added. They wait outside of the vault.
    case sharedFilesWait([SharedFileProblem])
}

/// The state of the main window: the folder tree, the open folder or the trash, the selection and the actions.
///
/// It belongs to one unlocked session. After a lock it is empty for good; create a new one after unlocking.
@MainActor @Observable
public final class VaultBrowser {
    public enum SelectionMode: Sendable {
        case replace, toggle, extend
    }

    public private(set) var location = VaultLocation.folder(nil)
    /// The whole folder tree in the order it is shown, each folder followed by its subfolders.
    public private(set) var folders: [FolderNode] = []
    /// The content of `location`, or the results of a search instead of it, in the order it is shown.
    public private(set) var items: [CatalogEntry] = []
    private(set) var order: ItemOrder
    var search = VaultSearch()
    /// The list scrolls there and sets it to `nil`.
    var scrollRequest: ScrollRequest?
    public internal(set) var usage: StorageUsage?
    /// Whether the vault synchronizes. Until then nothing in the window speaks of iCloud.
    public private(set) var isSynchronized = false
    /// The status of items and folders that were on the screen or selected. After a load the old one stays until the new one is known.
    var statuses: [FileID: ItemStatus] = [:]
    /// The items belong to `location`. Until then nothing is known about them, not even that there are none.
    public private(set) var isLoaded = false
    public private(set) var isTrashEmpty = true
    /// `nil` unless the trash is being emptied.
    public internal(set) var emptyTrashProgress: EmptyTrashProgress?
    /// The last load failed and there is nothing to show.
    public private(set) var loadFailed = false
    /// Grows with every finished load, so that rows know when to ask for their status again.
    public private(set) var revision = 0
    /// Changes when thumbnails have arrived, so that rows without one ask again.
    var thumbnailVersion = 0 {
        didSet { if thumbnailVersion != oldValue { updateFoldersWithPicture() } }
    }
    /// From `SyncState`.
    @ObservationIgnored var replacedThumbnailVersion = 0 {
        didSet { if replacedThumbnailVersion != oldValue { thumbnailsDidChange() } }
    }
    /// Changes when thumbnails were replaced, so that also rows with one ask again.
    private(set) var pictureVersion = 0
    /// The folders with a picture the user chose.
    var foldersWithPicture: Set<FileID> = []
    /// The folders with a photo or a video to choose from, also deeper in them.
    private(set) var foldersWithPictureSources: Set<FileID> = []
    @ObservationIgnored var pictureQuery: Task<Void, Never>?
    public private(set) var selection: Set<FileID> = []
    /// Taps, on the Mac plain clicks, select and deselect items instead of opening them.
    public internal(set) var isSelecting = false
    /// The item the keyboard moves from.
    public private(set) var cursor: FileID?
    public private(set) var isLocked = false
    public var problem: BrowserProblem?
    /// Files that were not imported before the last lock, which ended the import or hid its result. Not a `problem`,
    /// which another error may replace before the user has read it; only the user's confirmation sets it to zero.
    var notImportedCount = 0

    public internal(set) var importProgress: ImportProgress? {
        didSet { if importProgress == nil, oldValue != nil { onImportEnd() } }
    }
    /// The finished import waiting for the user's decision about the originals.
    public internal(set) var importOutcome: ImportOutcome? {
        didSet { if oldValue?.photoDeletion == .checking, !isPhotoCheckRunning { onPhotoCheckEnd() } }
    }
    private var runningExports = 0
    /// How far each of them is.
    @ObservationIgnored private var exportSteps: [UUID: ExportStep] = [:]
    public var isExporting: Bool { runningExports > 0 }
    #if os(macOS)
    /// The dragged files that wait for the answer of the user before they are written.
    var exportQuestion: ItemsDrag?
    @ObservationIgnored var waitingQuestions: [ItemsDrag] = []
    /// The folder among the items that `WindowDrop` found under a drag.
    var folderUnderDrop: FileID?
    /// The last drag from this window.
    @ObservationIgnored var drag: ItemsDrag?
    /// The names of the files dragged since the unlock. Another app may ask for one when another folder is already open.
    @ObservationIgnored var draggedNames: [FileID: String] = [:]
    #endif

    @ObservationIgnored let service: any VaultService
    @ObservationIgnored let thumbnails: Thumbnails
    @ObservationIgnored let trashOriginal: @Sendable (URL) throws -> Void
    @ObservationIgnored private let onOpenFile: ((CatalogEntry) -> Void)?
    @ObservationIgnored private let onLocked: () -> Void
    @ObservationIgnored private var anchor: FileID?
    @ObservationIgnored private var loadNumber = 0
    @ObservationIgnored private let defaults: UserDefaults
    /// A folder sorted by name, which is what `order` needs, and the trash as the vault gives it.
    @ObservationIgnored private var loadedItems: [CatalogEntry] = [] { didSet { arrangeItems() } }
    /// Everything outside of the trash, each folder before what is in it.
    @ObservationIgnored private(set) var tree: [PlacedEntry] = [] {
        didSet { foldersWithPictureSources = FolderPictures.foldersWithSources(in: tree) }
    }
    @ObservationIgnored var indexing: Task<Void, Never>?
    /// The `revision` whose index is being made.
    @ObservationIgnored var indexedRevision: Int?
    /// The items that are really on the screen, unlike `shownRows`. Not observed: scrolling must not draw the whole list
    /// again.
    @ObservationIgnored var visibleItems: Set<FileID> = []
    /// The question for `usage` that runs now. There is never more than one, because each goes through all files.
    @ObservationIgnored var usageQuery: Task<Void, any Error>?
    /// Something has changed since the last question for `usage` began.
    @ObservationIgnored var isUsageStale = false
    @ObservationIgnored var usageUpdates: Task<Void, Never>?
    /// Tests replace it.
    @ObservationIgnored var pauseUsageUpdates: (Duration) async -> Void = VaultBrowser.sleep
    /// Tests replace it.
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { .now }
    /// The items whose status is from after the last load.
    @ObservationIgnored var currentStatuses: Set<FileID> = []
    /// How many times each item is on the screen with its status. More than once while the list changes to the grid.
    @ObservationIgnored var shownRows: [FileID: Int] = [:] {
        didSet { if shownRows.keys != oldValue.keys { reportShownItems() } }
    }
    /// The content of the window is hidden, so nobody sees the rows.
    @ObservationIgnored var isCovered = false {
        didSet { if isCovered != oldValue { reportShownItems() } }
    }
    @ObservationIgnored var shownItemsReport: Task<Void, Never>?
    @ObservationIgnored var importQueue: [ImportJob] = []
    @ObservationIgnored var cancelCurrentImport: (() -> Void)?
    /// Tests replace it.
    @ObservationIgnored var listFolder: OutsideFolder.List = OutsideFolder.list
    /// Only the Mac has a Trash the user can empty. Elsewhere the imported folders are not even read again. Tests replace
    /// it.
    @ObservationIgnored var offersTrash: Bool = {
        #if os(macOS)
        true
        #else
        false
        #endif
    }()
    /// The user has cancelled the current file, so it is not reported.
    @ObservationIgnored var isCurrentFileCancelled = false
    /// The vault was locked or the app ran out of time in the background, so the rest of the running import is only
    /// reported.
    @ObservationIgnored var isImportInterrupted = false
    /// Called when a running import moves forward and when it ends, but not while it stands still.
    @ObservationIgnored var onImportProgress: () -> Void = {}
    /// Called when a running import ends or is told to end, also by a lock. It may be called more than once.
    @ObservationIgnored var onImportEnd: () -> Void = {}
    @ObservationIgnored var backgroundImport: BackgroundImport?
    /// Only on the Mac.
    @ObservationIgnored var backgroundHold: BackgroundHold?
    /// Tests replace it.
    @ObservationIgnored var photoLibrary: any PhotoLibrary = SystemPhotoLibrary()
    /// The check of the originals in Photos before they are deleted.
    @ObservationIgnored var photoCheck: Task<Void, Never>?
    /// Called when a running check moves forward and when it has a result, but not while it stands still.
    @ObservationIgnored var onPhotoCheckProgress: () -> Void = {}
    /// Called when a check ends, also by a lock.
    @ObservationIgnored var onPhotoCheckEnd: () -> Void = {}
    /// Gets, after a lock, the number of files that were not imported and that the user has not been told about. It may
    /// be called more than once.
    @ObservationIgnored var onUnreportedFiles: (Int) -> Void = { _ in }
    /// Empty while the import uses no file.
    @ObservationIgnored let filesInUse = DispatchGroup()

    /// - Parameters:
    ///   - defaults: Keeps the order of the items.
    ///   - trashOriginal: Moves an imported original to the Trash of the Mac.
    ///   - onOpenFile: The one entry point for viewers. It gets a file, never a folder.
    ///     Without it, opening files is not offered.
    ///   - onLocked: Called once, after the Lock button or when the vault turns out to be locked. The browser is
    ///     already empty; the receiver locks the vault itself.
    public init(
        service: any VaultService, defaults: UserDefaults = .standard,
        trashOriginal: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        },
        onOpenFile: ((CatalogEntry) -> Void)? = nil,
        onLocked: @escaping () -> Void
    ) {
        self.service = service
        self.defaults = defaults
        order = ItemOrder(from: defaults)
        thumbnails = Thumbnails { try await service.thumbnail(of: $0) }
        self.trashOriginal = trashOriginal
        self.onOpenFile = onOpenFile
        self.onLocked = onLocked
    }

    /// A thumbnail was replaced here or on another device.
    func thumbnailsDidChange() {
        thumbnails.expire()
        pictureVersion += 1
        updateFoldersWithPicture()
    }

    // MARK: Browsing

    /// The open folder, `nil` for the top level and the trash.
    public var currentFolder: FolderNode? {
        guard case .folder(let id?) = location else { return nil }
        return folder(id)
    }

    /// The folders above the open one, from the top level down.
    public var currentPath: [FolderNode] {
        var path: [FolderNode] = []
        var parent = currentFolder?.parent
        while let id = parent, let node = folder(id) {
            path.insert(node, at: 0)
            parent = node.parent
        }
        return path
    }

    /// Where the way back leads: from a folder one level up, from the trash to the top level. `nil` at the top level.
    public var parentLocation: VaultLocation? {
        switch location {
        case .trash: .folder(nil)
        case .folder(nil): nil
        case .folder(let id?): .folder(folder(id)?.parent)
        }
    }

    public func folder(_ id: FileID) -> FolderNode? {
        folders.first { $0.id == id }
    }

    /// An item of the open folder or any folder of the tree.
    public func entry(_ id: FileID) -> CatalogEntry? {
        items.first { $0.id == id } ?? folder(id)?.entry
    }

    /// Ends the search.
    public func go(to location: VaultLocation) async {
        endSearch()
        if location != self.location {
            self.location = location
            loadedItems = []
            scrollRequest = nil
            isLoaded = false
            loadFailed = false
            endSelecting()
        }
        await reload()
    }

    public func canOpen(_ entry: CatalogEntry) -> Bool {
        location != .trash && (entry.kind == .folder || onOpenFile != nil)
    }

    /// Opens a folder here and a file in a viewer. Items in the trash have to be restored first.
    public func open(_ id: FileID) async {
        guard location != .trash, let entry = entry(id) else { return }
        if entry.kind == .folder { await go(to: .folder(id)) } else { onOpenFile?(entry) }
    }

    /// Loads everything again. When the open folder is gone, its nearest remaining parent opens.
    public func reload() async {
        guard !isLocked else { return }
        loadNumber += 1
        let number = loadNumber
        do {
            let (newFolders, newTree) = try await loadFolders()
            let newLocation = remainingLocation(in: newFolders)
            let newPictures = try await service.foldersWithPicture(among: newFolders.map(\.id))
            let trash = try await service.trash()
            let newItems =
                switch newLocation {
                case .folder(let id): await ItemOrder.byName(try await service.children(of: id))
                case .trash: trash
                }
            let newIsSynchronized = try await service.isSynchronized()
            guard number == loadNumber else { return }
            try await loadUsage()
            let newIndex = search.isActive ? await NameIndex.make(of: newTree) : nil
            // A newer load, or a lock, has replaced this one.
            guard number == loadNumber else { return }
            folders = newFolders
            tree = newTree
            // An older answer must not replace this one.
            pictureQuery?.cancel()
            foldersWithPicture = newPictures
            // The open folder is gone.
            if newLocation != location, !isShowingResults { endSelecting() }
            location = newLocation
            loadedItems = newItems
            search.index = newIndex
            isTrashEmpty = trash.isEmpty
            isSynchronized = newIsSynchronized
            isLoaded = true
            loadFailed = false
            revision += 1
            updateResults()
            let ids = Set(items.map(\.id))
            let shown = ids.union(newFolders.map(\.id))
            statuses = statuses.filter { shown.contains($0.key) }
            currentStatuses = []
            keepSelection(of: ids)
        } catch {
            guard number == loadNumber else { return }
            loadFailed = !isLoaded
            report(error)
        }
    }

    private struct PendingFolder {
        let entry: CatalogEntry
        let parent: FileID?
        let depth: Int
    }

    /// All folders and everything in them.
    private func loadFolders() async throws -> ([FolderNode], [PlacedEntry]) {
        var result: [FolderNode] = []
        var seen: Set<FileID> = []
        // A stack instead of recursion: folders may be nested to any depth.
        let top = try await service.children(of: nil)
        var tree = top.map { PlacedEntry(entry: $0, parent: nil) }
        var pending = top.filter { $0.kind == .folder }.reversed()
            .map { PendingFolder(entry: $0, parent: nil, depth: 0) }
        while let next = pending.popLast() {
            let id = next.entry.id
            guard seen.insert(id).inserted else { continue }
            let children: [CatalogEntry]
            do { children = try await service.children(of: id) } catch VaultError.itemNotFound {
                continue  // removed since its parent was read
            }
            result.append(
                FolderNode(entry: next.entry, parent: next.parent, depth: next.depth, itemCount: children.count))
            tree += children.map { PlacedEntry(entry: $0, parent: id) }
            pending += children.filter { $0.kind == .folder }.reversed()
                .map { PendingFolder(entry: $0, parent: id, depth: next.depth + 1) }
        }
        return (result, tree)
    }

    private func remainingLocation(in newFolders: [FolderNode]) -> VaultLocation {
        guard case .folder(var candidate) = location else { return location }
        let remaining = Set(newFolders.map(\.id))
        while let id = candidate, !remaining.contains(id) { candidate = folder(id)?.parent }
        return .folder(candidate)
    }

    // MARK: Order

    /// Choosing the same criterion again turns the direction. The selection stays.
    func sort(by criterion: ItemOrder.Criterion) {
        guard !isLocked, location != .trash else { return }
        order = order.choosing(criterion)
        order.store(in: defaults)
        arrangeItems()
    }

    /// Call it when the results of the search have changed.
    func arrangeItems() {
        items = location == .trash ? loadedItems : order.sorted(search.results ?? loadedItems)
    }

    // MARK: Selection

    public var selectedItems: [CatalogEntry] {
        items.filter { selection.contains($0.id) }
    }

    /// `extend` selects everything between the item selected last without extending and this one. While selecting, it
    /// adds that to what is selected.
    public func select(_ id: FileID, _ mode: SelectionMode = .replace) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        cursor = id
        switch mode {
        case .replace:
            selection = [id]
            anchor = id
        case .toggle:
            if selection.remove(id) == nil { selection.insert(id) }
            anchor = id
        case .extend:
            let start = items.firstIndex { $0.id == anchor } ?? index
            let range = Set(items[min(start, index)...max(start, index)].map(\.id))
            selection = isSelecting ? selection.union(range) : range
            anchor = items[start].id
        }
    }

    /// Moves the selection by a number of items and stops at the ends. Without a selection it starts at the first item.
    public func moveSelection(by offset: Int, extending: Bool = false) {
        guard !items.isEmpty else { return }
        let current = items.firstIndex { $0.id == cursor }
        let target = current.map { min(max($0 + offset, 0), items.count - 1) } ?? 0
        select(items[target].id, extending ? .extend : .replace)
    }

    public func selectAll() {
        selection = Set(items.map(\.id))
    }

    public func clearSelection() {
        selection = []
        cursor = nil
        anchor = nil
    }

    func keepSelection(of ids: Set<FileID>) {
        selection.formIntersection(ids)
        if let id = cursor, !ids.contains(id) { cursor = nil }
        if let id = anchor, !ids.contains(id) { anchor = nil }
    }

    // MARK: Export

    /// Runs the writing of one file outside of the vault and follows its progress.
    func trackExport(
        _ writing: (_ progress: @escaping @Sendable (ExportStep) -> Void) async throws -> Void
    ) async throws {
        let id = UUID()
        exportSteps[id] = .writing(0)
        runningExports += 1
        defer {
            exportSteps[id] = nil
            runningExports -= 1
            // After a lock another browser may be exporting.
            if !isExporting, !isLocked { backgroundHold?.end(.exporting) }
        }
        backgroundHold?.keep(.exporting)
        try await writing { [weak self] step in
            Task { @MainActor in self?.advanceExport(id, to: step) }
        }
    }

    /// Reports come from any thread and may arrive late or out of order.
    private func advanceExport(_ id: UUID, to step: ExportStep) {
        guard !isLocked, let earlier = exportSteps[id], step.isAhead(of: earlier) else { return }
        exportSteps[id] = step
        backgroundHold?.keep(.exporting)
    }

    // MARK: Lock and errors

    /// The Lock button.
    public func lock() {
        guard !isLocked else { return }
        close()
        onLocked()
    }

    /// Shows the error, unless it only says that somebody cancelled the work or locked the vault.
    func report(_ error: any Error) {
        guard !isLocked, !(error is CancellationError) else { return }
        let error = VaultError(error)
        guard error == .locked else {
            problem = .vault(error)
            return
        }
        close()
        onLocked()
    }

    /// Drops everything readable for good.
    func close() {
        isLocked = true
        #if os(macOS)
        refuseDrags()
        #endif
        interruptImport()
        onUnreportedFiles(unreportedFileCount)
        loadNumber += 1
        usageUpdates?.cancel()
        thumbnails.close()
        importQueue = []
        importProgress = nil
        keepOriginals()
        problem = nil
        notImportedCount = 0
        folders = []
        indexing?.cancel()
        // First, because the items are made from it.
        search = VaultSearch()
        loadedItems = []
        tree = []
        pictureQuery?.cancel()
        foldersWithPicture = []
        visibleItems = []
        scrollRequest = nil
        usage = nil
        isSynchronized = false
        isTrashEmpty = true
        emptyTrashProgress = nil
        statuses = [:]
        isLoaded = false
        loadFailed = false
        location = .folder(nil)
        endSelecting()
    }
}
