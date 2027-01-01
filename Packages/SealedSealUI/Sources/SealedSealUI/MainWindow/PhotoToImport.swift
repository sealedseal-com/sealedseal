import SealedSealCore

/// A photo or a video the user has chosen in Photos. Its content comes only when it is stored, and it may take long.
protocol PhotoToImport: Sendable {
    /// The one for the vault, which may still add a number to it.
    var name: String { get }
    /// The one of the library, `nil` when it is not known. It must never be written anywhere.
    var identifier: String? { get }
    /// Only its still photo is stored.
    var isLivePhoto: Bool { get }
    /// Gets the original and stores it with `service`. On any error nothing is left in the vault.
    ///
    /// A cancellation ends the waiting for the original at once. When this ends, nothing of the original is used any
    /// more. `progress` is called on any thread: with `.downloading` while the original is on its way, then with
    /// `.encrypting`.
    func store(
        in service: any VaultService, folder: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry
}
