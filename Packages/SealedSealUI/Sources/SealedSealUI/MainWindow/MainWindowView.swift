import SealedSealCore
import SwiftUI

/// The window of an unlocked vault: the folder tree on the left, the open folder on the right. A narrow window has
/// only the open folder and a way back.
struct MainWindowView: View {
    enum ItemLayout {
        case list, grid
    }

    let model: VaultBrowser
    @Binding var layout: ItemLayout
    @Environment(\.isNarrow) private var isNarrow
    @State private var prompt: Prompt?
    @State private var name = ""
    @State private var isChoosingFiles = false
    #if os(macOS)
    @State private var savePanel: NSSavePanel?
    #endif

    var body: some View {
        HStack(spacing: 0) {
            if !isNarrow {
                SidebarView(model: model, onPrompt: show)
                    .frame(width: Theme.Metrics.sidebarWidth)
                Theme.Colors.border.frame(width: 1)
            }
            VStack(spacing: 0) {
                if isNarrow {
                    NarrowHeaderView(model: model, layout: $layout, onPrompt: show)
                } else {
                    HeaderView(model: model, layout: $layout, onPrompt: show) { isChoosingFiles = true }
                }
                Theme.Colors.border.frame(height: 1)
                ItemsView(model: model, layout: layout, onPrompt: show)
                    .dropsIntoFolder(currentFolder, of: model, isEnabled: model.canImport)
                Theme.Colors.border.frame(height: 1)
                StatusBar(model: model)
            }
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        .task { await model.reload() }
        .fileImporter(
            isPresented: $isChoosingFiles,
            allowedContentTypes: [.jpeg, .heic, .mpeg4Movie, .quickTimeMovie, .pdf, .plainText],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): Task { await model.importFiles(urls, into: currentFolder) }
            case .failure: model.problem = .vault(.sourceUnreadable)
            }
        }
        .alert(
            Text(prompt?.title ?? .common("OK")), isPresented: isShowing { $0.prompt?.isAlert == true },
            presenting: prompt, actions: alertActions
        ) { prompt in
            if let message = prompt.message { Text(message) }
        }
        .sheet(isPresented: isShowing { $0.prompt.map { !$0.isAlert } ?? false }) {
            if case .move(let ids) = prompt {
                MoveSheet(folders: model.moveDestinations(for: Set(ids))) { target in
                    prompt = nil
                    if let target { Task { await model.move(ids, into: target.folder) } }
                }
            }
        }
        // Results of longer work wait until the user finishes what is open.
        .sheet(isPresented: .constant(prompt == nil && model.importOutcome != nil)) {
            if let outcome = model.importOutcome { ImportOutcomeView(model: model, outcome: outcome) }
        }
        .alert(
            Text(.mainWindow("Something went wrong")),
            isPresented: Binding(
                get: { prompt == nil && model.importOutcome == nil && model.problem != nil },
                set: { if !$0 { model.problem = nil } }),
            presenting: model.problem
        ) { _ in
            Button(.common("OK")) { model.problem = nil }
        } message: { problem in
            Text(problem.message)
        }
        #if os(macOS)
        // The panel shows the name of a file, so it must not outlive the window content after a lock.
        .onDisappear { savePanel?.cancel(nil) }
        #endif
    }

    private var currentFolder: FileID? { model.currentFolder?.id }

    private func isShowing(_ condition: @escaping (Self) -> Bool) -> Binding<Bool> {
        Binding(get: { condition(self) }, set: { if !$0 { prompt = nil } })
    }

    private func show(_ newPrompt: Prompt) {
        if case .rename(let entry) = newPrompt { name = entry.name } else { name = "" }
        prompt = newPrompt
    }

    @ViewBuilder private func alertActions(_ prompt: Prompt) -> some View {
        switch prompt {
        case .newFolder:
            TextField(.mainWindow("Name"), text: $name)
            Button(.mainWindow("Create")) { Task { [name] in await model.createFolder(named: name) } }
                .disabled(name.isEmpty)
        case .rename(let entry):
            TextField(.mainWindow("Name"), text: $name)
            Button(.mainWindow("Rename")) { Task { [name] in await model.rename(entry.id, to: name) } }
                .disabled(name.isEmpty)
        case .deletePermanently(let ids):
            Button(.mainWindow("Delete Permanently"), role: .destructive) {
                Task { await model.deletePermanently(ids) }
            }
        case .export(let entry):
            Button(.mainWindow("Export…")) { Task { await export(entry) } }
        case .move:
            EmptyView()
        }
        Button(.common("Cancel"), role: .cancel) {}
    }

    private func export(_ entry: CatalogEntry) async {
        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        panel.isExtensionHidden = false
        savePanel = panel
        let response = await panel.begin()
        savePanel = nil
        guard response == .OK, let target = panel.url else { return }
        await model.export(entry.id, to: target)
        #endif
    }
}

/// What the user is being asked before an action.
enum Prompt {
    case newFolder
    case rename(CatalogEntry)
    case move([FileID])
    case deletePermanently([FileID])
    case export(CatalogEntry)

    var isAlert: Bool {
        if case .move = self { false } else { true }
    }

    var title: LocalizedStringResource {
        switch self {
        case .newFolder: .mainWindow("New Folder")
        case .rename: .mainWindow("Rename")
        case .move: .mainWindow("Move to")
        case .deletePermanently(let ids): .mainWindow("Delete \(ids.count) items permanently?")
        case .export: .mainWindow("The file will leave the vault")
        }
    }

    var message: LocalizedStringResource? {
        switch self {
        case .newFolder, .rename, .move: nil
        case .deletePermanently: .mainWindow("This cannot be undone.")
        case .export:
            .mainWindow("The exported copy will not be encrypted. Anyone with access to it can read it.")
        }
    }
}

extension BrowserProblem {
    var message: LocalizedStringResource {
        switch self {
        case .vault(let error): error.message
        case .originalsKept(let count):
            .mainWindow("\(count) originals were not moved to the Trash. They changed or cannot be deleted.")
        }
    }
}
