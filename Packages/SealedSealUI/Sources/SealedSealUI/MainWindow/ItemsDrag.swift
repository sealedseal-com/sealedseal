#if os(macOS)
import AppKit
import SealedSealCore
import SwiftUI
import UniformTypeIdentifiers

/// Items dragged with the mouse. In the window they are moved. Files dropped into another app are exported through file
/// promises, after one question for the whole drag.
///
/// It holds only identifiers, so that no name outlives a lock when another app keeps the promise.
@MainActor
final class ItemsDrag: NSObject, Identifiable {
    private enum Answer { case unknown, allowed, refused }

    let ids: [FileID]
    /// The files that can leave the window and were not asked for yet. Each is written at most once.
    private(set) var promised: Set<FileID>
    /// How many files the question is about.
    let fileCount: Int
    private weak var model: VaultBrowser?
    private var isRunning = true
    private var answer = Answer.unknown
    private var waiting: [CheckedContinuation<Bool, Never>] = []
    /// The files are written one after another.
    private var lastExport: Task<Bool, Never>?
    /// The allowed files that are not written yet.
    private var unwrittenCount = 0

    init(_ entries: [CatalogEntry], of model: VaultBrowser) {
        ids = entries.map(\.id)
        // A folder cannot be exported, and only a part of the selection would be a surprise.
        promised = entries.contains { $0.kind == .folder } ? [] : Set(ids)
        fileCount = promised.count
        self.model = model
    }

    /// Whether the item is being dragged now.
    func isDragging(_ id: FileID) -> Bool { isRunning && ids.contains(id) }

    /// The items for the move when they are dropped in the window; `nil` when this drag is over. They then stay in the
    /// vault, whatever another app may still ask for.
    func takeForMove() -> [FileID]? {
        guard isRunning else { return nil }
        isRunning = false
        answer(false)
        return ids
    }

    func end(with operation: NSDragOperation) {
        isRunning = false
        if operation.isEmpty { return answer(false) }
        // The other app asks for the files a moment after the drop, and it may be active by then.
        if answer == .unknown, waiting.isEmpty { model?.backgroundHold?.keepForMoment(holdReason) }
    }

    /// Until the files are written, the drag holds off the lock in the background on its own, because it also waits for the
    /// other app and for the user.
    var holdReason: BackgroundHold.Reason { .drag(id) }

    // MARK: Export

    /// The first answer is valid for all the files.
    func answer(_ isAllowed: Bool) {
        guard answer == .unknown else { return }
        answer = isAllowed ? .allowed : .refused
        for continuation in waiting { continuation.resume(returning: isAllowed) }
        waiting = []
        if isAllowed {
            model?.backgroundHold?.keepForMoment(holdReason)
        } else {
            model?.backgroundHold?.end(holdReason)
        }
        model?.exportQuestionAnswered(self)
    }

    private func isAllowed() async -> Bool {
        guard answer == .unknown else { return answer == .allowed }
        guard let model, !model.isLocked else { return false }
        return await withCheckedContinuation { continuation in
            waiting.append(continuation)
            if waiting.count == 1 { model.ask(about: self) }
        }
    }

    /// The name for another app. A file that is not known any more will not be written.
    func name(of id: FileID) -> String {
        if answer != .refused, let name = model?.entry(id)?.name ?? model?.draggedNames[id] { return name }
        promised.remove(id)
        return "SealedSeal"
    }

    /// The errors are read by another app, so they say nothing about the file.
    func write(_ id: FileID, to target: URL) async throws {
        guard promised.remove(id) != nil, await isAllowed(), let model else { throw CocoaError(.userCancelled) }
        unwrittenCount += 1
        let previous = lastExport
        let export = Task {
            _ = await previous?.value
            return await model.exportDragged(id, of: self, to: target)
        }
        lastExport = export
        guard await export.value else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Called before the export itself ends, so that nothing locks the vault between two files.
    fileprivate func fileDidEnd() {
        unwrittenCount -= 1
        if unwrittenCount > 0 || !promised.isEmpty {
            model?.backgroundHold?.keepForMoment(holdReason)
        } else {
            model?.backgroundHold?.end(holdReason)
        }
    }

    // MARK: Dragging

    /// Next to the tip of the pointer, which stays visible.
    static let pictureOffset = CGSize(width: 10, height: 10)

    /// What the system drags, with one picture for all the items. `point` is the pointer in a flipped view.
    func draggingItems(at point: CGPoint, scale: CGFloat) -> [NSDraggingItem] {
        let entries = ids.compactMap { model?.entry($0) }
        guard !entries.isEmpty else { return [] }
        let renderer = ImageRenderer(content: DragPicture(entries: entries).environment(\.colorScheme, .dark))
        renderer.scale = scale
        let picture = renderer.nsImage
        let frame = CGRect(
            origin: CGPoint(x: point.x + Self.pictureOffset.width, y: point.y + Self.pictureOffset.height),
            size: picture?.size ?? CGSize(width: 1, height: 1))
        let writers: [any NSPasteboardWriting] =
            promised.isEmpty
            ? [Self.marker()] : entries.map { FilePromise(id: $0.id, type: Self.type(of: $0), drag: self) }
        return writers.enumerated().map { index, writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(frame, contents: index == 0 ? picture : nil)
            return item
        }
    }

    /// Only says that the items are from this window. Which ones they are does not leave the app.
    private static func marker() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Data(), forType: .vaultItems)
        return item
    }

    static func type(of entry: CatalogEntry) -> UTType {
        let byName = UTType(filenameExtension: (entry.name as NSString).pathExtension, conformingTo: .data)
        if let byName, !byName.isDynamic { return byName }
        return switch entry.kind {
        case .photo: .image
        case .video: .movie
        case .pdf: .pdf
        case .text: .plainText
        case .other, .folder: .data
        }
    }
}

extension ItemsDrag: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        Self.operations(for: context)
    }

    /// The items stay in the vault, so other apps only get a copy.
    static func operations(for context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .move, .generic] : .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        end(with: operation)
    }
}

extension ItemsDrag: NSFilePromiseProviderDelegate {
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (provider as? FilePromise).map { name(of: $0.id) } ?? "SealedSeal"
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL) async throws {
        guard let id = (provider as? FilePromise)?.id else { throw CocoaError(.userCancelled) }
        try await write(id, to: url)
    }
}

/// One dragged file. The pasteboard gets its type and the marker of the window, but neither its name nor identifier.
final class FilePromise: NSFilePromiseProvider {
    let id: FileID

    @MainActor init(id: FileID, type: UTType, drag: ItemsDrag) {
        self.id = id
        super.init()
        fileType = type.identifier
        delegate = drag
        // The delegate is weak, and the other app may ask after the next drag has started.
        userInfo = drag
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [.vaultItems]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == .vaultItems ? Data() : super.pasteboardPropertyList(forType: type)
    }
}

extension NSPasteboard.PasteboardType {
    static let vaultItems = Self(VaultItemsDrag.type.identifier)
}

extension VaultBrowser {
    func startDrag(of entries: [CatalogEntry]) -> ItemsDrag? {
        // Not by the location: the folders in the sidebar can be dragged also when the trash is open.
        guard !isLocked, !entries.isEmpty, entries.allSatisfy({ $0.trashedAt == nil }) else { return nil }
        let drag = ItemsDrag(entries, of: self)
        for entry in entries where drag.promised.contains(entry.id) { draggedNames[entry.id] = entry.name }
        self.drag = drag
        if !drag.promised.isEmpty { backgroundHold?.keep(drag.holdReason) }
        return drag
    }

    fileprivate func ask(about drag: ItemsDrag) {
        backgroundHold?.keep(drag.holdReason)
        // The time may have been over, and then the drag is refused.
        guard !isLocked else { return }
        if exportQuestion == nil { exportQuestion = drag } else { waitingQuestions.append(drag) }
    }

    fileprivate func exportQuestionAnswered(_ drag: ItemsDrag) {
        waitingQuestions.removeAll { $0 === drag }
        guard exportQuestion === drag else { return }
        exportQuestion = nil
        // Later, so that the alert of this question closes first.
        Task {
            if exportQuestion == nil, !waitingQuestions.isEmpty { exportQuestion = waitingQuestions.removeFirst() }
        }
    }

    /// After a lock nothing that was dragged can be written.
    func refuseDrags() {
        for drag in [drag, exportQuestion].compactMap(\.self) + waitingQuestions { drag.answer(false) }
        drag = nil
        draggedNames = [:]
    }

    /// Returns whether the whole file was written. Otherwise nothing is left of it and the user is told why.
    fileprivate func exportDragged(_ id: FileID, of drag: ItemsDrag, to target: URL) async -> Bool {
        guard !isLocked else { return false }
        do {
            try await trackExport { [service] progress in
                defer { drag.fileDidEnd() }
                try await Self.exportNewFile(id, to: target, from: service, progress: progress)
            }
            return true
        } catch {
            // Only the first of several failures is shown.
            if problem == nil || error as? VaultError == .locked { report(error) }
            return false
        }
    }

    /// `VaultService.export` replaces the target, so the file is first created here, where an existing one is refused.
    @concurrent private nonisolated static func exportNewFile(
        _ id: FileID, to target: URL, from service: any VaultService,
        progress: @escaping @Sendable (ExportStep) -> Void
    ) async throws {
        let path = target.path(percentEncoded: false)
        let file = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw errno == ENOSPC ? VaultError.diskFull : VaultError.exportFailed }
        Darwin.close(file)
        do { try await service.export(id, to: target, progress: progress) } catch {
            unlink(path)
            throw error
        }
    }
}

/// The question before dragged files are written.
struct DragExportQuestion: ViewModifier {
    let model: VaultBrowser
    /// Nothing else is open that the user has to finish first.
    let isFree: Bool

    func body(content: Content) -> some View {
        content
            .alert(
                Text(Self.title(for: model.exportQuestion?.fileCount ?? 1)),
                // Only a button answers, never the closing of the alert.
                isPresented: Binding(get: { isFree && model.exportQuestion != nil }, set: { _ in }),
                presenting: model.exportQuestion
            ) { drag in
                Button(.mainWindow("Export")) { drag.answer(true) }
                Button(.common("Cancel"), role: .cancel) { drag.answer(false) }
            } message: { drag in
                Text(Self.message(for: drag.fileCount))
            }
            // The cover hides the question while another app is active.
            .onChange(of: model.exportQuestion?.id) { _, id in
                if id != nil { NSApp.activate() }
            }
    }

    static func title(for count: Int) -> LocalizedStringResource {
        count == 1 ? .mainWindow("The file will leave the vault") : .mainWindow("\(count) files will leave the vault")
    }

    static func message(for count: Int) -> LocalizedStringResource {
        count == 1
            ? .mainWindow("The exported copy will not be encrypted. Anyone with access to it can read it.")
            : .mainWindow("The exported copies will not be encrypted. Anyone with access to them can read them.")
    }
}
#endif
