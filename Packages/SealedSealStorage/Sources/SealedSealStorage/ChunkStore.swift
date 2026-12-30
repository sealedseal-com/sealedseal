import Foundation
import SealedSealCore
import Synchronization

extension FileID {
    /// 32 lowercase hex digits, the name of the file in the database, on the disk and in iCloud.
    public var hex: String {
        bytes.map { String($0 >> 4, radix: 16) + String($0 & 0xf, radix: 16) }.joined()
    }

    /// Accepts only the form `hex` returns.
    public init?(hex: String) {
        let digits = hex.compactMap(\.hexDigitValue)
        guard digits.count == 32 else { return nil }
        let bytes = stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
        // The comparison refuses capital letters and any other characters.
        guard let id = try? FileID(bytes: Data(bytes)), id.hex == hex else { return nil }
        self = id
    }
}

/// The directory of one running import. It is locked until `unlock` or deinit; the system releases the lock also when
/// the process dies, so a cleanup can tell a leftover from an import that still runs, even in another process.
final class StagingArea: Sendable {
    let directory: URL
    private let lock: Mutex<Int32?>

    /// Returns nil when somebody else holds the lock.
    fileprivate init?(locking directory: URL) throws {
        // Close-on-exec: a child process would otherwise keep the lock.
        let file = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard file >= 0 else { throw StorageError(errno: errno) }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(file)
            guard code == EWOULDBLOCK else { throw StorageError(errno: code) }
            return nil
        }
        self.directory = directory
        lock = Mutex(file)
    }

    deinit {
        unlock()
    }

    func unlock() {
        lock.withLock {
            if let file = $0 { close(file) }
            $0 = nil
        }
    }
}

/// Sealed chunks as files: `chunks/<file id>/<index>`, and `staging/<uuid>/<index>` while an import runs.
///
/// `makeStaging`, `adopt`, `adoptChunk` and `removeLeftovers` must be called inside `Database.transaction`. Its write
/// lock closes the gap between creating a staging directory and locking it, and between a move and the commit, even
/// against another process. A handoff has no database, so there the cleanup spares new directories instead.
struct ChunkStore: Sendable {
    private let root: URL
    private let fileSystem: any FileSystem

    init(root: URL, fileSystem: any FileSystem) {
        self.root = root
        self.fileSystem = fileSystem
    }

    private var chunks: URL { root.appending(path: "chunks") }
    private var staging: URL { root.appending(path: "staging") }

    private func directory(of id: FileID) -> URL { chunks.appending(path: id.hex) }

    /// Marks the vault as open until the result goes away. To be called inside `Database.transaction`.
    func lockHandle() -> HandleLock? {
        // Exists in every vault with content. Without it there is nothing to protect yet, so a failure is not an error.
        try? fileSystem.createDirectory(chunks)
        return HandleLock(chunks)
    }

    func makeStaging() throws -> StagingArea {
        try fileSystem.createDirectory(staging)
        let directory = staging.appending(path: UUID().uuidString.lowercased())
        try fileSystem.createDirectory(directory)
        guard let area = try StagingArea(locking: directory) else { throw StorageError.io(errno: EWOULDBLOCK) }
        return area
    }

    func write(_ sealed: Data, index: Int, to staging: StagingArea) throws {
        try fileSystem.write(sealed, to: staging.directory.appending(path: String(index)))
    }

    /// Moves a downloaded chunk into the staging directory.
    func moveIn(_ file: URL, index: Int, to staging: StagingArea) throws {
        try fileSystem.sync(file)
        try fileSystem.move(file, to: staging.directory.appending(path: String(index)))
    }

    /// Makes the staging directory the durable content of the file. When this throws, the content of the file is as
    /// before; when a later step of the transaction fails, the caller removes the content.
    func adopt(_ staging: StagingArea, as id: FileID) throws {
        try fileSystem.flush(staging.directory)
        try fileSystem.createDirectory(chunks)
        try fileSystem.move(staging.directory, to: directory(of: id))
        do {
            try flushChunks()
        } catch {
            try? fileSystem.remove(directory(of: id))
            throw error
        }
        staging.unlock()
    }

    /// Adds one chunk to the content of the file, with the same guarantees as `adopt`.
    func adoptChunk(_ index: Int, from staging: StagingArea, into id: FileID) throws {
        let name = String(index)
        let target = directory(of: id)
        try fileSystem.flush(staging.directory)
        try fileSystem.createDirectory(chunks)
        try fileSystem.createDirectory(target)
        try fileSystem.move(staging.directory.appending(path: name), to: target.appending(path: name))
        do {
            try fileSystem.flush(target)
            try flushChunks()
        } catch {
            try? fileSystem.remove(target.appending(path: name))
            throw error
        }
    }

    func read(_ id: FileID, index: Int) throws -> Data {
        do {
            return try fileSystem.read(url(of: id, index: index))
        } catch StorageError.io(errno: ENOENT) {
            throw StorageError.contentNotLocal(chunks: [index])
        }
    }

    func url(of id: FileID, index: Int) -> URL { directory(of: id).appending(path: String(index)) }

    /// Whether one chunk is on this device, without listing the others.
    func isLocal(_ index: Int, of id: FileID) throws -> Bool {
        var info = stat()
        guard lstat(url(of: id, index: index).path, &info) != 0 else { return true }
        let code = errno
        guard code == ENOENT else { throw StorageError(errno: code) }
        return false
    }

    func localIndexes(of id: FileID) throws -> Set<Int> {
        Set(try names(in: directory(of: id)).compactMap(Self.index))
    }

    func remove(_ id: FileID) throws {
        try fileSystem.remove(directory(of: id))
    }

    func remove(_ index: Int, of id: FileID) throws {
        try fileSystem.remove(url(of: id, index: index))
    }

    /// Removes the staging directory. What cannot be removed now is left to `removeLeftovers`.
    func discard(_ staging: StagingArea) {
        // Still locked, so that a cleanup in another process does not remove it at the same time.
        try? fileSystem.remove(staging.directory)
        staging.unlock()
    }

    /// Removes the staging directories nobody holds that were last changed before `date`. Without a database this keeps a
    /// directory that another process has just created and not locked yet.
    func removeStaging(before date: Date) throws {
        for name in try names(in: staging) {
            let directory = staging.appending(path: name)
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)) < date
            else { continue }
            do {
                guard let area = try StagingArea(locking: directory) else { continue }
                discard(area)
            } catch StorageError.io(errno: ENOENT) {}
        }
    }

    /// Removes what an interrupted import, release or deletion left behind: every chunk that is not in `known` and
    /// every staging directory nobody holds.
    func removeLeftovers(known: [FileID: Set<Int>]) throws {
        for name in try names(in: chunks) {
            let directory = chunks.appending(path: name)
            guard let id = FileID(hex: name), let indexes = known[id], !indexes.isEmpty else {
                try fileSystem.remove(directory)
                continue
            }
            for chunk in try names(in: directory) where !(Self.index(chunk).map(indexes.contains) ?? false) {
                try fileSystem.remove(directory.appending(path: chunk))
            }
        }
        for name in try names(in: staging) {
            do {
                guard let area = try StagingArea(locking: staging.appending(path: name)) else { continue }
                defer { area.unlock() }
                try fileSystem.remove(area.directory)
            } catch StorageError.io(errno: ENOENT) {
                // An import in another process has just discarded it.
            }
        }
    }

    /// Makes the names in `chunks` durable, and `chunks` itself, which may have just been created.
    private func flushChunks() throws {
        try fileSystem.flush(chunks)
        try fileSystem.flush(root)
    }

    /// The names in a directory; a missing directory is empty.
    private func names(in directory: URL) throws -> [String] {
        do {
            return try fileSystem.names(in: directory)
        } catch StorageError.io(errno: ENOENT) {
            return []
        }
    }

    /// The index of a chunk file, or nil for a name `write` would not create.
    private static func index(_ name: String) -> Int? {
        guard let index = Int(name), index >= 0, String(index) == name else { return nil }
        return index
    }
}
