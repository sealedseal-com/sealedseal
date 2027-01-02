import Foundation

/// Lets the cache limit see the other open handles of the same vault, also in other processes. Every handle holds a
/// shared `flock` on the `chunks` directory; only the one that gets the exclusive lock may release content by itself.
/// The system drops the lock also when the process dies.
///
/// Everything except the end of the lock must happen inside `Database.transaction`. Its write lock guarantees that
/// nobody else holds the exclusive lock at that moment, so taking the shared one never has to wait, and that nobody can
/// use the gap while one lock is changed to the other. The directory of the vault itself is not used, because the app
/// locks it to keep other instances away.
final class HandleLock: Sendable {
    /// Opened separately by every handle, so that two of them in one process exclude each other too.
    private let file: Int32

    /// Returns nil when the directory cannot be locked. Such a handle still works, but never releases content by itself.
    init?(_ directory: URL) {
        // A child process would otherwise keep the lock. Close-on-exec alone is not enough: until the child runs its
        // own program, it has a copy of the file, and another handle would be refused although this one is gone.
        file = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_CLOFORK)
        // When this fails, `deinit` closes the file.
        guard file >= 0, flock(file, LOCK_SH | LOCK_NB) == 0 else { return nil }
    }

    deinit {
        if file >= 0 { close(file) }
    }

    /// Runs `body` while no other handle is open. Returns nil without running it when there is one.
    func whileAlone<Result>(_ body: () throws -> Result) rethrows -> Result? {
        // Also after a refusal, which may have cost the shared lock.
        defer { _ = flock(file, LOCK_SH | LOCK_NB) }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else { return nil }
        return try body()
    }
}
