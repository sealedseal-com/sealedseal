import Foundation
import SealedSealCore

/// The search by name in the whole vault. It lives only in memory and a lock wipes all of it at once.
struct VaultSearch {
    /// iPhone and iPad: the field is open. The Mac shows it always.
    var isOpen = false
    var text = ""
    /// What is shown instead of the open folder, by name as `ItemOrder` needs it; `nil` while there is nothing to search
    /// for.
    var results: [CatalogEntry]?
    /// `nil` until somebody searches.
    var index: NameIndex?
    /// The first item that was on the screen before the results.
    var place: FileID?

    var isActive: Bool { isOpen || !text.isEmpty }
}

/// An item the list should scroll to.
struct ScrollRequest: Equatable {
    let id: FileID
    var isAtTop = false
}

extension VaultBrowser {
    var isShowingResults: Bool { search.results != nil }

    /// Whether the open folder is on the screen, so that it can take new items.
    var showsFolder: Bool { location != .trash && !isShowingResults }

    /// The Trash is not searched, so there is no search in it.
    var canSearch: Bool { location != .trash && !isLocked }

    func isShowing(_ location: VaultLocation) -> Bool { !isShowingResults && self.location == location }

    /// The search button on iPhone and iPad.
    func openSearch() {
        guard canSearch else { return }
        search.isOpen = true
        prepareIndex()
    }

    func search(for text: String) {
        guard canSearch, text != search.text else { return }
        search.text = text
        updateResults()
        if isShowingResults, let first = items.first { scrollRequest = ScrollRequest(id: first.id, isAtTop: true) }
    }

    /// Returns to the open folder and the place in it.
    func endSearch() {
        search.text = ""
        updateResults()
        search = VaultSearch()
    }

    /// Goes to the folder a result is in and selects the result there.
    func showInFolder(_ id: FileID) async {
        guard let index = search.index, index.contains(id) else { return }
        await go(to: .folder(index.parent(of: id)))
        guard !isShowingResults, items.contains(where: { $0.id == id }) else { return }
        select(id)
        scrollRequest = ScrollRequest(id: id)
    }

    /// The names of the folders a result is in, from the top level down and empty for the top level. `nil` outside of
    /// the results, where everything is in the open folder.
    func folderNames(above id: FileID) -> [String]? {
        isShowingResults ? search.index?.folderNames(above: id) : nil
    }

    /// Filters again after a change of the text or of the vault. Fast enough for every key, see `VaultSearchTests`.
    func updateResults() {
        let words = NameIndex.words(in: search.text)
        guard !words.isEmpty else { return showFolderAgain() }
        // Until the index is ready the window stays as it is.
        guard let index = search.index else { return prepareIndex() }
        if !isShowingResults {
            clearSelection()
            let first = items.first { visibleItems.contains($0.id) }?.id
            search.place = first == items.first?.id ? nil : first
        }
        search.results = index.entries(with: words)
        arrangeItems()
        if !selection.isEmpty || cursor != nil { keepSelection(of: Set(items.map(\.id))) }
    }

    private func showFolderAgain() {
        guard isShowingResults else { return }
        search.results = nil
        arrangeItems()
        endSelecting()
        scrollRequest = search.place.map { ScrollRequest(id: $0, isAtTop: true) }
        search.place = nil
    }

    private func prepareIndex() {
        guard search.index == nil, indexedRevision != revision else { return }
        let revision = revision
        indexedRevision = revision
        indexing = Task { [tree] in
            let index = await NameIndex.make(of: tree)
            // After a newer load the tree is another one, and that load takes care of it.
            guard !isLocked, revision == self.revision else { return }
            indexedRevision = nil
            guard search.isActive else { return }
            search.index = index
            updateResults()
        }
    }
}
