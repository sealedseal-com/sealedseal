import Foundation

/// Where a handed over file lies. A path may contain private names, so the results say only one of these words.
public enum FilePlace: String, Sendable {
    case ownTemporary = "own tmp"
    case ownContainer = "own container"
    case photoLibrary = "photo library"
    case iCloudDrive = "iCloud Drive"
    case fileProvider = "file provider"
    case otherContainer = "container of another app"
    case other = "elsewhere"

    public init(of file: URL, home: URL, temporary: URL) {
        let path = Self.path(file)
        let isInside = { (folder: URL) in path.hasPrefix(Self.path(folder) + "/") }
        self =
            if isInside(temporary) {
                .ownTemporary
            } else if isInside(home) {
                .ownContainer
            } else if path.contains("/Media/DCIM/") || path.contains("/Media/PhotoData/") {
                .photoLibrary
            } else if path.contains("/Mobile Documents/") {
                .iCloudDrive
            } else if path.contains("/File Provider Storage/") {
                .fileProvider
            } else if path.contains("/Containers/") {
                .otherContainer
            } else {
                .other
            }
    }

    /// The system uses both `/var` and `/private/var` for the same folder.
    private static func path(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }
}
