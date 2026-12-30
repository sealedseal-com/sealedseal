import Foundation

/// The few file operations the storage needs, replaceable in tests. All of them report failures as `StorageError`.
protocol FileSystem: Sendable {
    /// Creates one directory; an existing one is not an error.
    func createDirectory(_ url: URL) throws
    /// Creates a new file readable only by its owner and returns once all bytes are passed to the drive.
    /// They survive a loss of power only after a following `flush`.
    func write(_ data: Data, to url: URL) throws
    /// Passes all bytes of a file written by somebody else to the drive, as `write` does.
    func sync(_ file: URL) throws
    /// Makes the names in the directory, and everything passed to the drive before, survive a loss of power.
    func flush(_ directory: URL) throws
    /// Moves an item in one step. An existing target is an error and stays unchanged.
    func move(_ source: URL, to target: URL) throws
    /// Makes a copy of a file that shares its data on the drive. Returns `false` and creates nothing when the two places
    /// cannot share data. An existing target is an error.
    func clone(_ file: URL, to target: URL) throws -> Bool
    /// Copies the bytes of a file, durable as those of `write`. An existing target is an error.
    func copy(_ file: URL, to target: URL) throws
    /// Removes an item with everything in it; a missing item is not an error.
    func remove(_ url: URL) throws
    func read(_ url: URL) throws -> Data
    func names(in directory: URL) throws -> [String]
    /// The space available for data the user asked to store, including what the system can free for it.
    func availableCapacity(at url: URL) throws -> Int64
}

struct PosixFileSystem: FileSystem {
    func createDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) != 0 else { return }
        let code = errno
        var info = stat()
        guard code == EEXIST, stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw StorageError(errno: code)
        }
    }

    func write(_ data: Data, to url: URL) throws {
        let file = try Self.check { open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) }
        defer { close(file) }
        do {
            try data.withUnsafeBytes { bytes in
                var written = 0
                while written < bytes.count {
                    // One call may write only a part, and refuses more than Int32.max bytes.
                    let part = UnsafeRawBufferPointer(rebasing: bytes[written...].prefix(Int(Int32.max)))
                    written += try Self.check { Darwin.write(file, part.baseAddress, part.count) }
                }
            }
            _ = try Self.check { fsync(file) }
        } catch {
            unlink(url.path)
            throw error
        }
    }

    func sync(_ file: URL) throws {
        let file = try Self.check { open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        defer { close(file) }
        _ = try Self.check { fsync(file) }
    }

    func flush(_ directory: URL) throws {
        let file = try Self.check { open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        defer { close(file) }
        // `fsync` alone may leave the data in the cache of the drive.
        _ = try Self.check { fcntl(file, F_FULLFSYNC) }
    }

    func move(_ source: URL, to target: URL) throws {
        // Plain `rename` would replace an existing file or empty directory.
        _ = try Self.check { renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) }
    }

    func clone(_ file: URL, to target: URL) throws -> Bool {
        guard clonefile(file.path, target.path, UInt32(CLONE_NOFOLLOW)) != 0 else { return true }
        let code = errno
        guard code == ENOTSUP || code == EXDEV else { throw StorageError(errno: code) }
        return false
    }

    func copy(_ file: URL, to target: URL) throws {
        let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        guard copyfile(file.path, target.path, nil, flags) == 0 else {
            let code = errno
            // A file that was there before must stay.
            if code != EEXIST { unlink(target.path) }
            throw StorageError(errno: code)
        }
        try sync(target)
    }

    func remove(_ url: URL) throws {
        // Not `removefile`, which the SDK of macOS 26 does not offer to Swift. `FTS_PHYSICAL` never follows a symbolic
        // link, `FTS_NOCHDIR` keeps the current directory of the process.
        let tree = url.path.withCString { path -> UnsafeMutablePointer<FTS>? in
            var paths = [UnsafeMutablePointer(mutating: path), nil]
            return fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil)
        }
        guard let tree else { throw StorageError(errno: errno) }
        defer { fts_close(tree) }
        while true {
            errno = 0
            guard let item = fts_read(tree) else {
                let code = errno
                guard code == 0 else { throw StorageError(errno: code) }
                return
            }
            let code: Int32
            switch Int32(item.pointee.fts_info) {
            case FTS_D:
                // Comes again as `FTS_DP`, after its content.
                continue
            case FTS_DP:
                code = rmdir(item.pointee.fts_accpath) == 0 ? 0 : errno
            case FTS_DNR, FTS_ERR, FTS_NS:
                code = item.pointee.fts_errno
            default:
                code = unlink(item.pointee.fts_accpath) == 0 ? 0 : errno
            }
            guard code == 0 || code == ENOENT else { throw StorageError(errno: code) }
        }
    }

    func read(_ url: URL) throws -> Data {
        let file = try Self.check { open(url.path, O_RDONLY | O_CLOEXEC) }
        defer { close(file) }
        var info = stat()
        _ = try Self.check { fstat(file, &info) }

        var data = Data(count: Int(info.st_size))
        let count = try data.withUnsafeMutableBytes { bytes in
            var count = 0
            while count < bytes.count {
                let part = UnsafeMutableRawBufferPointer(rebasing: bytes[count...].prefix(Int(Int32.max)))
                let read = try Self.check { Darwin.read(file, part.baseAddress, part.count) }
                if read == 0 { break }
                count += read
            }
            return count
        }
        return count == data.count ? data : data.prefix(count)
    }

    func names(in directory: URL) throws -> [String] {
        // `FileManager` does not report the code of the system for a missing directory.
        guard let stream = opendir(directory.path) else { throw StorageError(errno: errno) }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                let code = errno
                guard code == 0 else { throw StorageError(errno: code) }
                return names
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { throw StorageError.io(errno: EILSEQ) }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    func availableCapacity(at url: URL) throws -> Int64 {
        // A new URL, because an old one may hold cached values.
        let url = URL(filePath: url.path)
        do {
            let values = try url.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
            ])
            // Some file systems report 0 for important usage.
            return max(values.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values.volumeAvailableCapacity ?? 0))
        } catch {
            throw Self.storageError(error)
        }
    }

    /// Repeats a system call interrupted by a signal and turns its failure into an error.
    private static func check<Result: SignedInteger>(_ call: () -> Result) throws -> Result {
        while true {
            let result = call()
            if result >= 0 { return result }
            let code = errno
            guard code == EINTR else { throw StorageError(errno: code) }
        }
    }

    /// Keeps only the code; an error of Foundation contains the path.
    private static func storageError(_ error: any Error) -> StorageError {
        var current: NSError? = error as NSError
        while let next = current {
            if next.domain == NSPOSIXErrorDomain { return StorageError(errno: Int32(next.code)) }
            current = next.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return .io(errno: EIO)
    }
}

extension StorageError {
    init(errno code: Int32) {
        self = code == ENOSPC || code == EDQUOT ? .diskFull : .io(errno: code)
    }

    /// Whether an error of the system, or one it was caused by, means a full disk.
    static func isDiskFull(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        while let next = current {
            switch next.domain {
            case NSPOSIXErrorDomain where StorageError(errno: Int32(next.code)) == .diskFull: return true
            case NSCocoaErrorDomain where next.code == NSFileWriteOutOfSpaceError: return true
            default: current = next.userInfo[NSUnderlyingErrorKey] as? NSError
            }
        }
        return false
    }
}
