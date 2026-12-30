import Foundation
import SealedSealCore

/// Where sealed files wait until the app takes them into the vault, in a container shared with the share extension:
/// `<vault id>/staging/<uuid>` while a file is being written, `<vault id>/ready/<uuid>` when it is whole and durable.
///
/// One file is a directory with `entry`, `thumbnail` if there is one, and `chunks/<index>`. All of it is sealed as in
/// the vault; the name of the directory is the record name of the entry.
struct HandoffFolder: Sendable {
    let url: URL

    init(container: URL, vaultID: UUID) {
        url = container.appending(path: vaultID.uuidString.lowercased(), directoryHint: .isDirectory)
    }

    /// Creates `staging` in it, one locked directory for each file being written.
    func store(_ fileSystem: any FileSystem) -> ChunkStore { ChunkStore(root: url, fileSystem: fileSystem) }

    var ready: URL { url.appending(path: "ready", directoryHint: .isDirectory) }

    static func entry(in item: URL) -> URL { item.appending(path: "entry") }
    static func thumbnail(in item: URL) -> URL { item.appending(path: "thumbnail") }
    static func chunks(in item: URL) -> URL { item.appending(path: "chunks", directoryHint: .isDirectory) }
}
