import Foundation
import SealedSealUI

/// Keeps other instances of the app away from the folder of the vault. The system releases it when the process ends,
/// however it ends.
final class FolderLock: Sendable {
    private let descriptor: Int32

    /// `nil` when the folder does not exist. Throws `VaultError.inUse` when another instance holds it.
    init?(_ folder: URL) throws {
        descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw VaultError(errno: code)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            // The descriptor is closed by `deinit`, which also runs when `init` throws here.
            let code = errno
            throw code == EWOULDBLOCK ? VaultError.inUse : VaultError(errno: code)
        }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    /// Creates the folder with all missing ones above it, readable only by the owner. Each new name is made durable,
    /// because the vault may soon hold the only copy of a file.
    static func createFolder(_ folder: URL) throws {
        let folder = folder.absoluteURL
        var info = stat()
        guard stat(folder.path, &info) != 0 else { return }
        guard errno == ENOENT else { throw VaultError(errno: errno) }
        let parent = folder.deletingLastPathComponent()
        try createFolder(parent)
        // Another instance may have created it in the meantime.
        guard mkdir(folder.path, 0o700) == 0 || errno == EEXIST else { throw VaultError(errno: errno) }

        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw VaultError(errno: errno) }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_FULLFSYNC) == 0 else { throw VaultError(errno: errno) }
    }
}
