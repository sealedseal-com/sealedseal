import CryptoKit
import Foundation
import SealedSealCore
// Not `@testable`: these tests use only what the apps can use.
import SealedSealStorage
import Testing

/// What local storage promises as a whole, with the real chunk size and realistic amounts of data.
@Suite(.timeLimit(.minutes(5))) struct AcceptanceTests {
    /// "A file can be imported, the app closed, and the file read again with no network."
    @Test func importedFilesSurviveClosing() async throws {
        let scenario = try Scenario()
        let store = try await scenario.importEverything()
        let before = try await store.tree()
        #expect(before.mapValues(\.digest) == scenario.expectedDigests)
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.children(of: nil) }

        // Only what is on the disk and the password.
        let reopened = try scenario.unlock()
        #expect(await reopened.unreadableEntryCount == 0)
        let after = try await reopened.tree()
        #expect(after.mapValues(\.digest) == scenario.expectedDigests)
        #expect(after.mapValues(\.id) == before.mapValues(\.id))
        await reopened.close()
    }

    @Test func nothingIsReadableAfterFullScenario() async throws {
        let scenario = try Scenario()
        await (try await scenario.importEverything()).close()
        let store = try scenario.unlock()
        let tree = try await store.tree()
        let photo = try #require(tree["Osobní věci/Dovolená 2026/Pláž večer.jpg"]?.id)
        let document = try #require(tree["Osobní věci/Výpis z účtu.pdf"]?.id)
        let folder = try #require(tree["Osobní věci/Dovolená 2026"]?.id)
        let video = try #require(tree["Osobní věci/Dovolená 2026/Potápění.mp4"]?.id)

        _ = try await store.rename(document, to: "Přejmenovaný výpis.pdf")
        _ = try await store.rename(folder, to: "Přejmenovaná složka")
        try await store.moveToTrash(photo)
        try await store.markUploaded(video)
        try await store.release(video)
        #expect(try await store.trash().map(\.id) == [photo])
        #expect(try await store.status(of: video).state == .inCloudOnly)

        let secrets = try scenario.secrets(also: ["Přejmenovaný výpis.pdf", "Přejmenovaná složka"])
        // Open, so also with the write-ahead log, and closed.
        try scenario.expectNothingReadable(secrets, storedSources: ["Pláž večer.jpg", "Výpis z účtu.pdf"])
        await store.close()
        try scenario.expectNothingReadable(secrets, storedSources: ["Pláž večer.jpg", "Výpis z účtu.pdf"])
    }

    #if os(macOS)
    /// In a process of its own, because the other tests running at the same time use memory too.
    @Test func largeFileUsesLittleMemory() async throws {
        let directory = try TemporaryDirectory()
        // Removes the data also when the process crashes.
        defer { withExtendedLifetime(directory) {} }
        let path = directory.url.path
        await #expect(processExitsWith: .success) { [path = path as String] in
            let directory = URL(filePath: path)
            let source = directory.appending(path: "Dlouhé video.mov")
            let length: Int64 = 1_000_000_000
            // A real video, so that its thumbnail is made too; the rest is a box that players skip.
            let movie = try await TestMedia.movie(seconds: 2)
            let boxLength = UInt32(length - Int64(movie.count))
            let start = movie + withUnsafeBytes(of: boxLength.bigEndian) { Data($0) } + Data("free".utf8)
            let digest = try writeRandomFile(to: source, startingWith: start, length: length)
            let vault = try VaultHeader.create(password: "password", kdf: quickKDF())
            let store = try VaultStore.create(
                at: directory.appending(path: "Vault"), header: vault.header, vaultKey: vault.vaultKey,
                configuration: configuration)
            let baseline = try memoryFootprint().current

            let entry = try await store.importFile(at: source)
            let afterImport = try memoryFootprint().peak - baseline
            #expect(try await store.thumbnail(of: entry.id) != nil)
            let readDigest = try await store.openContent(entry.id).digest(length: length)
            let afterReading = try memoryFootprint().peak - baseline

            #expect(readDigest == digest)
            #expect(afterImport < 100_000_000)
            #expect(afterReading < 100_000_000)
            await store.close()
        }
    }

    /// The way of the share extension, which the system ends when it takes too much memory.
    @Test func largeSharedFileUsesLittleMemory() async throws {
        let directory = try TemporaryDirectory()
        defer { withExtendedLifetime(directory) {} }
        let path = directory.url.path
        await #expect(processExitsWith: .success) { [path = path as String] in
            let directory = URL(filePath: path)
            let source = directory.appending(path: "Disk.qqq")
            let length: Int64 = 400_000_000
            let digest = try writeRandomFile(to: source, startingWith: Data(), length: length)
            let vault = try VaultHeader.create(password: "password", kdf: quickKDF())
            let container = directory.appending(path: "Handoff")
            let writer = HandoffWriter(container: container, vaultID: vault.header.vaultID, vaultKey: vault.vaultKey)
            let baseline = try memoryFootprint().current

            try await writer.write(source)
            #expect(try memoryFootprint().peak - baseline < 48 << 20)
            writer.close()
            let store = try VaultStore.create(
                at: directory.appending(path: "Vault"), header: vault.header, vaultKey: vault.vaultKey,
                configuration: configuration)
            let entry = try #require(try await store.takeOverHandoff(from: container).added.first)
            #expect(entry.kind == .other)
            #expect(try await store.openContent(entry.id).digest(length: length) == digest)
            await store.close()
        }
    }
    #endif

    @Test func largeCatalogOpens() async throws {
        let content = Data("Made-up note".utf8)
        let vault = try await largeVault(content: content)
        let store = try VaultStore.open(at: vault.root, vaultKey: vault.vaultKey, configuration: configuration)

        let folders = try await store.children(of: nil)
        #expect(folders.count == 500)
        #expect(await store.unreadableEntryCount == 0)
        let files = try await store.children(of: try #require(folders.last).id)
        #expect(files.count == 19)
        let file = try #require(files.last)
        #expect(try await store.openContent(file.id).read(0..<Int64(content.count)) == content)
        await store.close()
    }

    #if os(macOS)
    /// Processor time in a process of its own: time on the clock also counts waiting for the tests running at the same
    /// time, which on a busy machine takes longer than the opening itself.
    ///
    /// The limit is 2 seconds on a real Mac, where it takes about 1. The shared virtual machines of CI are several times
    /// slower at times, so there the test catches only a gross slowdown.
    @Test func largeCatalogOpensQuickly() async throws {
        await #expect(processExitsWith: .success) {
            let vault = try await largeVault(content: Data("Made-up note".utf8))

            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let store = try VaultStore.open(at: vault.root, vaultKey: vault.vaultKey, configuration: configuration)
            let folders = try await store.children(of: nil)
            let duration = Duration.nanoseconds(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start)

            #expect(folders.count == 500)
            let isCI = ProcessInfo.processInfo.environment["CI"] != nil
            #expect(duration < .seconds(isCI ? 10 : 2))
            await store.close()
        }
    }
    #endif
}

/// A closed vault with 10,000 entries together with the folders.
private func largeVault(content: Data) async throws -> TestVault {
    let vault = try TestVault()
    await (try vault.create()).close()
    try vault.fill(folderCount: 500, filesPerFolder: 19, content: content)
    return vault
}

// MARK: - Scenario

private let configuration = StorageConfiguration(cacheLimitBytes: 1_000_000_000, keepEverythingLocal: false)

/// Made-up files of all kinds in nested folders and an empty directory for the vault.
private struct Scenario {
    private static let password = "correct horse battery staple"

    private struct Source {
        let folders: [String]
        let name: String
        let start: [UInt8]
        /// Of one, two and three chunks.
        let length: Int
    }

    private static let sources = [
        Source(
            folders: ["Osobní věci", "Dovolená 2026"], name: "Pláž večer.jpg", start: [0xff, 0xd8, 0xff, 0xe0],
            length: 3_000_000),
        Source(
            folders: ["Osobní věci", "Dovolená 2026"], name: "Potápění.mp4",
            start: [0, 0, 0, 0x18] + Array("ftyp".utf8),
            length: 9_000_000),
        Source(folders: ["Osobní věci"], name: "Výpis z účtu.pdf", start: Array("%PDF-1.7\n".utf8), length: 5_000_000),
        Source(folders: [], name: "Poznámky.txt", start: Array("Made-up notes\n".utf8), length: 2000),
    ]

    private let directory: TemporaryDirectory
    private let root: URL
    private let header: VaultHeader
    private let vaultKey: VaultKey
    private let contents: [Data]

    init() throws {
        directory = try TemporaryDirectory()
        root = directory.url.appending(path: "Vault")
        let vault = try VaultHeader.create(password: Self.password)
        (header, vaultKey) = (vault.header, vault.vaultKey)
        contents = Self.sources.map { Data($0.start) + randomData($0.length - $0.start.count) }
        for (source, content) in zip(Self.sources, contents) {
            try content.write(to: directory.url.appending(path: source.name))
        }
    }

    /// By path; a folder has no digest.
    var expectedDigests: [String: SHA256.Digest?] {
        var digests: [String: SHA256.Digest?] = [:]
        for (source, content) in zip(Self.sources, contents) {
            for depth in source.folders.indices {
                digests.updateValue(nil, forKey: source.folders[...depth].joined(separator: "/"))
            }
            digests[(source.folders + [source.name]).joined(separator: "/")] = SHA256.hash(data: content)
        }
        return digests
    }

    func importEverything() async throws -> VaultStore {
        let store = try VaultStore.create(at: root, header: header, vaultKey: vaultKey, configuration: configuration)
        for source in Self.sources {
            var parent: FileID?
            for name in source.folders {
                let existing = try await store.children(of: parent).first { $0.name == name }
                if let existing {
                    parent = existing.id
                } else {
                    parent = try await store.createFolder(named: name, in: parent).id
                }
            }
            _ = try await store.importFile(at: directory.url.appending(path: source.name), into: parent)
        }
        return store
    }

    func unlock() throws -> VaultStore {
        let header = try #require(try VaultStore.storedHeader(at: root))
        return try VaultStore.open(
            at: root, vaultKey: try header.unlock(password: Self.password), configuration: configuration)
    }

    /// What must not be on the disk, with a description for a failure.
    func secrets(also names: [String]) throws -> [(description: String, bytes: Data)] {
        var secrets = [(description: "vault key", bytes: vaultKey.rawBytes)]
        for name in Set(Self.sources.flatMap { $0.folders + [$0.name] } + names) {
            for form in [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping] {
                for encoding in [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian] {
                    secrets.append(("\(name) in \(encoding)", try #require(form.data(using: encoding))))
                }
            }
        }
        for (source, content) in zip(Self.sources, contents) {
            for offset in [0, content.count / 2, content.count - 32] {
                secrets.append(("\(source.name) at \(offset)", content.dropFirst(offset).prefix(32)))
            }
        }
        return secrets
    }

    /// Searches the content and the path of every file of the vault. `storedSources` are those whose content must
    /// still be there, so that an empty vault does not pass.
    func expectNothingReadable(_ secrets: [(description: String, bytes: Data)], storedSources: [String]) throws {
        let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        var size = 0
        var isDatabaseSearched = false
        for path in paths {
            #expect(!secrets.contains { Data(path.utf8).contains(bytes: $0.bytes) })
            let url = root.appending(path: path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let data = try Data(contentsOf: url)
            size += data.count
            // Also proves that the search finds what is there.
            if data.contains(bytes: Data("SQLite format 3".utf8)) { isDatabaseSearched = true }
            for secret in secrets where data.contains(bytes: secret.bytes) {
                Issue.record("\(secret.description) is readable in \(path)")
            }
        }
        #expect(isDatabaseSearched)
        let storedSize = Self.sources.filter { storedSources.contains($0.name) }.reduce(0) { $0 + $1.length }
        #expect(size > storedSize)
    }
}

private struct TreeItem {
    let id: FileID
    /// `nil` for a folder.
    let digest: SHA256.Digest?
}

extension VaultStore {
    /// Everything outside the trash by its path, with the SHA-256 of each file read by pieces.
    fileprivate func tree(in folder: FileID? = nil, path: String = "") throws -> [String: TreeItem] {
        var tree: [String: TreeItem] = [:]
        for entry in try children(of: folder) {
            let path = path + entry.name
            if entry.kind == .folder {
                tree[path] = TreeItem(id: entry.id, digest: nil)
                tree.merge(try self.tree(in: entry.id, path: path + "/")) { _, new in new }
            } else {
                let length = try #require(entry.layout).plaintextLength
                tree[path] = TreeItem(id: entry.id, digest: try openContent(entry.id).digest(length: length))
            }
        }
        return tree
    }
}

// MARK: - Helpers

private let pieceSize = 4 * 1024 * 1024

extension ContentReader {
    fileprivate func digest(length: Int64) throws -> SHA256.Digest {
        var hash = SHA256()
        for start in stride(from: 0, to: length, by: pieceSize) {
            hash.update(data: try read(start..<min(start + Int64(pieceSize), length)))
        }
        return hash.finalize()
    }
}

extension Data {
    /// Much faster than `range(of:)` in a debug build.
    fileprivate func contains(bytes: Data) -> Bool {
        withUnsafeBytes { data in
            bytes.withUnsafeBytes { memmem(data.baseAddress, data.count, $0.baseAddress, $0.count) != nil }
        }
    }
}

private func randomData(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
    return data
}

/// Weak parameters, only to keep the tests quick.
private func quickKDF() -> KDFParameters {
    KDFParameters(salt: KDFParameters.standard().salt, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
}

#if os(macOS)
/// Writes by pieces and returns the SHA-256.
private func writeRandomFile(to url: URL, startingWith start: Data, length: Int64) throws -> SHA256.Digest {
    try Data().write(to: url)
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    var hash = SHA256()
    hash.update(data: start)
    try file.write(contentsOf: start)
    for offset in stride(from: Int64(start.count), to: length, by: pieceSize) {
        let piece = randomData(Int(min(Int64(pieceSize), length - offset)))
        hash.update(data: piece)
        try file.write(contentsOf: piece)
    }
    return hash.finalize()
}

/// `phys_footprint` of this process now and its highest value since the process started, in bytes.
private func memoryFootprint() throws -> (current: Int64, peak: Int64) {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    try #require(result == 0)
    return (Int64(info.ri_phys_footprint), Int64(info.ri_lifetime_max_phys_footprint))
}
#endif
