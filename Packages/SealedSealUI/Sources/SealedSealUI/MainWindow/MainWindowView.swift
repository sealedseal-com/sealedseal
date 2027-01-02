import SealedSealCore
import SwiftUI

/// The window of an unlocked vault: the top-level folders on the left, the open folder on the right. A narrow window has
/// only the open folder, a way back and a bar with the actions at the bottom. The Mac has the actions in a row under the
/// header.
struct MainWindowView: View {
    enum ItemLayout: String {
        case list, grid
    }

    let model: VaultBrowser
    @Binding var layout: ItemLayout
    /// Opens the settings on iPhone and iPad; the Mac has them in the menu of the app.
    var onSettings: (() -> Void)?
    @Environment(\.isNarrow) private var isNarrow
    @Environment(\.isTouch) private var isTouch
    @Environment(ShareOut.self) private var shareOut: ShareOut?
    @Environment(SyncModel.self) private var sync: SyncModel?
    @State private var prompt: Prompt?
    @State private var isKeyboardOpen = false
    #if os(macOS)
    /// The open panel for an export or an import.
    @State private var panel: NSSavePanel?
    #else
    @State private var isImporting = false
    @State private var importChoice = ImportChoice.files
    #if os(iOS)
    @State private var isPickingPhotos = false
    #endif
    #endif

    var body: some View {
        HStack(spacing: 0) {
            if !isNarrow {
                SidebarView(model: model, onPrompt: show, onSettings: onSettings)
                    .frame(width: Theme.Metrics.sidebarWidth)
                // Like the backgrounds next to it, also under the title bar or the status bar.
                Theme.Colors.border.frame(width: 1).ignoresSafeArea()
            }
            VStack(spacing: 0) {
                if model.isSelecting, isTouch {
                    SelectionHeaderView(model: model, onPrompt: show)
                } else if isNarrow {
                    NarrowHeaderView(model: model)
                } else {
                    HeaderView(model: model, layout: $layout, onPrompt: show, onImport: chooseImport)
                }
                Theme.Colors.border.frame(height: 1)
                if !isTouch {
                    ActionRowView(model: model, onPrompt: show)
                    Theme.Colors.border.frame(height: 1)
                }
                ItemsView(model: model, layout: layout, onPrompt: show)
                    #if os(macOS)
                .modifier(WindowDrop(model: model))
                    #else
                .dropsIntoFolder(currentFolder, of: model, isEnabled: model.canImport)
                    #endif
                    .modifier(ResultsAnnouncement(model: model))
                Theme.Colors.border.frame(height: 1)
                StatusBar(model: model, onSettings: onSettings)
                if isNarrow, model.showsActionBar(isKeyboardOpen: isKeyboardOpen) {
                    Theme.Colors.border.frame(height: 1)
                    ActionBarView(
                        model: model, layout: $layout, onPrompt: show, onSettings: onSettings, onImport: chooseImport)
                }
            }
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .task { await model.reload() }
        .watchesKeyboard($isKeyboardOpen)
        #if !os(macOS)
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: importChoice == .folder ? [.folder] : [.item],
            allowsMultipleSelection: importChoice == .files
        ) { result in
            switch result {
            case .success(let urls):
                let isFolder = importChoice == .folder
                Task {
                    if isFolder {
                        await model.importFolders(urls, into: currentFolder)
                    } else {
                        await model.importFiles(urls, into: currentFolder)
                    }
                }
            case .failure: model.problem = .vault(.sourceUnreadable)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $isPickingPhotos) {
            PhotosPickerView { photos in
                isPickingPhotos = false
                let folder = currentFolder
                Task { await model.importPhotos(photos, into: folder) }
            }
            .ignoresSafeArea()
        }
        #endif
        #endif
        .alert(
            Text(prompt?.title ?? .common("OK")), isPresented: isShowing { $0.prompt?.isAlert == true },
            presenting: prompt, actions: alertActions
        ) { prompt in
            if let message = prompt.message { Text(message) }
        }
        .sheet(isPresented: isShowing { $0.prompt.map { !$0.isAlert } ?? false }) {
            switch prompt {
            case .newFolder:
                NameSheet(title: .mainWindow("New Folder"), action: .mainWindow("Create"), name: "") { name in
                    finishPrompt { if let name { await model.createFolder(named: name) } }
                }
            case .rename(let entry):
                NameSheet(title: .mainWindow("Rename"), action: .mainWindow("Rename"), name: entry.name) { name in
                    finishPrompt { if let name { await model.rename(entry.id, to: name) } }
                }
            case .move(let ids):
                MoveSheet(folders: model.moveDestinations(for: Set(ids))) { target in
                    finishPrompt { if let target { await model.move(ids, into: target.folder) } }
                }
            case .choosePicture(let folder):
                PictureSheet(model: model, folder: folder.id) { source in
                    finishPrompt { if let source { await model.setPicture(of: folder.id, from: source) } }
                }
            case .deletePermanently, .emptyTrash, .export, nil: EmptyView()
            }
        }
        // Results of longer work wait until the user finishes what is open.
        .sheet(isPresented: .constant(isFree && model.importOutcome != nil)) {
            if let outcome = model.importOutcome { ImportOutcomeView(model: model, outcome: outcome) }
        }
        .alert(
            Text(.mainWindow("Something went wrong")),
            isPresented: Binding(
                get: { isFree && model.importOutcome == nil && model.notImportedCount > 0 },
                set: { if !$0 { model.notImportedCount = 0 } }),
            presenting: model.notImportedCount
        ) { _ in
            Button(.common("OK")) { model.notImportedCount = 0 }
        } message: { count in
            Text(.mainWindow("\(count) files were not imported. Import them again."))
        }
        .alert(
            Text(model.problem?.title ?? .mainWindow("Something went wrong")),
            isPresented: Binding(
                get: {
                    isFree && model.importOutcome == nil && model.notImportedCount == 0 && model.problem != nil
                },
                set: { if !$0 { model.problem = nil } }),
            presenting: model.problem
        ) { _ in
            Button(.common("OK")) { model.problem = nil }
        } message: { problem in
            if let message = problem.message { Text(message) }
        }
        .alert(
            Text(UploadTaskText.hintTitle),
            isPresented: Binding(
                get: { hasNothingToReport && sync?.showsUploadHint == true },
                set: { if !$0 { sync?.confirmUploadHint() } })
        ) {
            Button(.common("OK")) { sync?.confirmUploadHint() }
        } message: {
            let texts = UploadTaskText.hint(isForWiFi: sync?.largeFilesWaitForWiFi == true)
            Text(verbatim: texts.map { String(localized: $0) }.joined(separator: " "))
        }
        #if os(macOS)
        .modifier(DragExportQuestion(model: model, isFree: prompt == nil))
        // The panel shows the name of a file, so it must not outlive the window content after a lock.
        .onDisappear { panel?.cancel(nil) }
        #endif
    }

    /// Nothing the user has to answer first is open.
    private var isFree: Bool {
        #if os(macOS)
        prompt == nil && shareOut?.step == nil && model.exportQuestion == nil
        #else
        prompt == nil && shareOut?.step == nil
        #endif
    }

    private var hasNothingToReport: Bool {
        isFree && model.importOutcome == nil && model.notImportedCount == 0 && model.problem == nil
    }

    private var currentFolder: FileID? { model.currentFolder?.id }

    private func isShowing(_ condition: @escaping (Self) -> Bool) -> Binding<Bool> {
        Binding(get: { condition(self) }, set: { if !$0 { prompt = nil } })
    }

    private func chooseImport(_ choice: ImportChoice) {
        #if os(macOS)
        guard panel == nil else { return }
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = true
        panel = openPanel
        let folder = currentFolder
        Task {
            let response = await openPanel.begin()
            if panel === openPanel { panel = nil }
            if response == .OK { await model.importItems(openPanel.urls, into: folder) }
        }
        #else
        #if os(iOS)
        if choice == .photos {
            isPickingPhotos = true
            return
        }
        #endif
        importChoice = choice
        isImporting = true
        #endif
    }

    private func show(_ newPrompt: Prompt) {
        // It comes a moment after the click, when something else may be open.
        if case .emptyTrash = newPrompt, prompt != nil { return }
        prompt = newPrompt
    }

    /// Closes the sheet. Only once: Return can reach both the field and the default button.
    private func finishPrompt(_ action: @escaping () async -> Void) {
        guard prompt != nil else { return }
        prompt = nil
        Task { await action() }
    }

    @ViewBuilder private func alertActions(_ prompt: Prompt) -> some View {
        switch prompt {
        case .deletePermanently(let ids):
            Button(.mainWindow("Delete Permanently"), role: .destructive) {
                Task { await model.deletePermanently(ids) }
            }
        case .emptyTrash(let contents):
            Button(.mainWindow("Empty Trash"), role: .destructive) {
                Task { await model.emptyTrash(contents) }
            }
        case .export(let entry):
            Button(.mainWindow("Export…")) { Task { await export(entry) } }
        case .newFolder, .rename, .move, .choosePicture:
            EmptyView()
        }
        Button(.common("Cancel"), role: .cancel) {}
            .keyboardShortcut(prompt.isCancelDefault ? .defaultAction : nil)
    }

    private func export(_ entry: CatalogEntry) async {
        #if os(macOS)
        // Only one is known at a time, and after a lock each has to be closed.
        panel?.cancel(nil)
        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = entry.name
        savePanel.isExtensionHidden = false
        panel = savePanel
        let response = await savePanel.begin()
        if panel === savePanel { panel = nil }
        guard response == .OK, let target = savePanel.url else { return }
        await model.export(entry.id, to: target)
        #endif
    }
}

/// What the user is being asked before an action.
enum Prompt {
    case newFolder
    case rename(CatalogEntry)
    case move([FileID])
    /// For a folder.
    case choosePicture(CatalogEntry)
    case deletePermanently([FileID])
    case emptyTrash(TrashContents)
    case export(CatalogEntry)

    var isAlert: Bool {
        switch self {
        case .newFolder, .rename, .move, .choosePicture: false
        case .deletePermanently, .emptyTrash, .export: true
        }
    }

    var isCancelDefault: Bool {
        if case .emptyTrash = self { true } else { false }
    }

    var title: LocalizedStringResource {
        switch self {
        case .newFolder: .mainWindow("New Folder")
        case .rename: .mainWindow("Rename")
        case .move: .mainWindow("Move to")
        case .choosePicture: .mainWindow("Choose a Picture")
        case .deletePermanently(let ids): .mainWindow("Delete \(ids.count) items permanently?")
        case .emptyTrash: .mainWindow("Empty the Trash?")
        case .export: .mainWindow("The file will leave the vault")
        }
    }

    var message: LocalizedStringResource? {
        switch self {
        case .newFolder, .rename, .move, .choosePicture: nil
        case .deletePermanently: .mainWindow("This cannot be undone.")
        case .emptyTrash(let contents): Self.message(count: contents.items.count, size: contents.size)
        case .export:
            .mainWindow("The exported copy will not be encrypted. Anyone with access to it can read it.")
        }
    }

    private static func message(count: Int, size: Int64) -> LocalizedStringResource {
        .mainWindow(
            "\(count) items (\(size, format: .vaultSize)) and all they contain will be deleted on all devices and cannot be restored."
        )
    }
}

extension BrowserProblem {
    var title: LocalizedStringResource {
        switch self {
        case .vault, .originalsKept: .mainWindow("Something went wrong")
        case .filesStay(let count): .mainWindow("\(count) files stay until they are uploaded")
        case .trashNotEmptied(let count, _): .mainWindow("\(count) items were left in the Trash")
        case .openFileDeleted: .mainWindow("The file was deleted on another device.")
        case .sharedFilesWait(let problems): .mainWindow("\(problems.count) shared files are not in the vault")
        }
    }

    /// `nil` when the title says everything.
    var message: LocalizedStringResource? {
        switch self {
        case .filesStay, .openFileDeleted: nil
        case .vault(let error), .trashNotEmptied(_, let error): error.message
        case .sharedFilesWait(let problems): Self.message(of: problems)
        case .originalsKept(let count):
            .mainWindow("\(count) originals were not moved to the Trash. They changed or cannot be deleted.")
        }
    }

    /// One message is enough: first what the user can do something about.
    private static func message(of problems: [SharedFileProblem]) -> LocalizedStringResource {
        for case .failed(let error) in problems { return error.message }
        return problems.contains(.newerVersion)
            ? .mainWindow("A newer version of SealedSeal is needed. Update the app.")
            : .mainWindow("The saved data is damaged. Share the originals again.")
    }
}
