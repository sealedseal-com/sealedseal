/// A part of the vault in iCloud: a custom zone in the private database of the user. The raw value is its name.
public enum CloudZone: String, CaseIterable, Sendable {
    /// The vault header and the entries. Separate, so that it can be fetched first and quickly.
    case catalog = "Catalog"
    case thumbnails = "Thumbnails"
    /// Sealed chunks of files. Never listed, only fetched by name.
    case chunks = "Chunks"
}
