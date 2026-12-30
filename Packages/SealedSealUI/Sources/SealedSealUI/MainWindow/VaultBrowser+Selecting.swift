import SealedSealCore

/// Selecting several items by touch on iPhone and iPad.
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
        // Items in the trash cannot be opened, so a tap selects them for the menu in the header.
        guard isSelecting || location == .trash else { return false }
        select(id, isSelecting ? .toggle : .replace)
        return true
    }
}
