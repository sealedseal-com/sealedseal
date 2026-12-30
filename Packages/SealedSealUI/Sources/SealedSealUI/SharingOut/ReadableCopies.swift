import Foundation

/// The only place where readable content of the vault lies on the disk: the copies that are being shared from iPhone and
/// iPad. Each share has a folder of its own in one folder inside the container of the app.
struct ReadableCopies: Sendable {
    /// Not in the App Group, which the share extension can read too.
    static let standard = ReadableCopies(
        folder: FileManager.default.temporaryDirectory.appending(path: "SharedOut", directoryHint: .isDirectory))

    let folder: URL
    /// Replaced only in tests, because a Mac refuses it while its screen is locked or on a volume without protection.
    private let setProtection: @Sendable (FileProtectionType, URL) throws -> Void
    /// `nil` when it is not known.
    let freeBytes: @Sendable () -> Int64?

    init(
        folder: URL, setProtection: (@Sendable (FileProtectionType, URL) throws -> Void)? = nil,
        freeBytes: (@Sendable () -> Int64?)? = nil
    ) {
        self.folder = folder
        self.setProtection =
            setProtection ?? { try FileManager.default.setAttributes([.protectionKey: $0], ofItemAtPath: $1.path) }
        self.freeBytes = freeBytes ?? { Self.freeBytes(at: folder.deletingLastPathComponent()) }
    }

    /// An empty protected file for the content. Without the protection there is none.
    func makeTarget(named name: String, number: Int, of share: UUID) throws -> URL {
        do { return try makeProtectedFile(named: name, number: number, of: share) } catch {
            // Its own text would contain the name and the path.
            throw (error as? CocoaError)?.code == .fileWriteOutOfSpace ? VaultError.diskFull : .exportFailed
        }
    }

    /// In a folder of its own, so that files with equal names keep them. Throws the error of the system.
    func makeProtectedFile(named name: String, number: Int, of share: UUID) throws -> URL {
        guard !name.contains("/") else { throw VaultError.invalidName }
        let parent = shareFolder(share).appending(path: "\(number)", directoryHint: .isDirectory)
        for directory in [folder, shareFolder(share), parent] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try protect(directory)
        }
        let target = parent.appending(path: name, directoryHint: .notDirectory)
        try Data().write(to: target, options: .withoutOverwriting)
        try protect(target)
        return target
    }

    /// Whoever has a file open can still read it to the end.
    func remove(_ share: UUID) {
        try? FileManager.default.removeItem(at: shareFolder(share))
        // Succeeds only when no other share is in it.
        rmdir(folder.path)
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func shareFolder(_ share: UUID) -> URL {
        folder.appending(path: share.uuidString, directoryHint: .isDirectory)
    }

    private func protect(_ url: URL) throws {
        try setProtection(.complete, url)
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private static func freeBytes(at url: URL) -> Int64? {
        // Without cached values, which a URL keeps.
        let url = URL(filePath: url.path)
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        // Volumes that cannot tell the first one say 0.
        if let bytes = values.volumeAvailableCapacityForImportantUsage, bytes > 0 { return bytes }
        return values.volumeAvailableCapacity.map(Int64.init)
    }
}
