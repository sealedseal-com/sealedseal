import SealedSealCore

/// Selecting several items by taps, on the Mac by plain clicks.
extension VaultBrowser {
    /// - Parameter id: The item whose menu started the mode. It is selected; what was selected without it is not kept.
    public func startSelecting(with id: FileID? = nil) {
        guard isLoaded, !items.isEmpty, !isSelecting else { return }
        isSelecting = true
        if let id, !selection.contains(id) { select(id) }
    }

    /// The Done button.
    public func endSelecting() {
        isSelecting = false
        clearSelection()
    }

    /// Returns `false` when a tap on the item should open it.
    func selectByTap(_ id: FileID) -> Bool {
        // Items in the trash cannot be opened, so a tap selects them for the menu of the window.
        guard isSelecting || location == .trash else { return false }
        select(id, isSelecting ? .toggle : .replace)
        return true
    }

    /// Returns `true` when a click on the Mac should also open the item. While selecting, each click adds or removes the
    /// item, also the second one of a double click.
    func selectByClick(_ id: FileID, _ mode: SelectionMode, count: Int) -> Bool {
        select(id, isSelecting && mode == .replace ? .toggle : mode)
        return count == 2 && !isSelecting
    }

    /// Escape on the Mac: first the selecting ends, then the search.
    func cancelByEscape() {
        if isSelecting { endSelecting() } else { endSearch() }
    }
}
