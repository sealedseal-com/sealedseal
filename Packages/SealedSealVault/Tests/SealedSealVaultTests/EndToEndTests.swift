import CoreGraphics
import Foundation
import ImageIO
import SealedSealCore
import SealedSealStorage
import SealedSealUI
import Synchronization
import Testing

@testable import SealedSealVault

/// The vault as the app uses it, on the real storage with the real encryption, without a window.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct EndToEndTests {
    private let password = "correct horse battery"
    private let marker = Data("READABLE-CONTENT-MARKER".utf8)
    private let place = TemporaryPlace()

    /// Random content with a marker in every megabyte, to be searched for in the vault.
    private func makeSource(_ name: String, length: Int) throws -> (url: URL, content: Data) {
        var generator = SystemRandomNumberGenerator()
        var content = Data(capacity: length + 8)
        while content.count < length { withUnsafeBytes(of: generator.next()) { content.append(contentsOf: $0) } }
        content = content.prefix(length)
        for start in stride(from: 0, to: length - marker.count, by: 1 << 20) {
            content.replaceSubrange(start..<start + marker.count, with: marker)
        }
        let folder = place.directory.appending(path: "Sources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        try content.write(to: url)
        return (url, content)
    }

    private func readAll(_ id: FileID, from service: StoredVaultService) async throws -> Data {
        let reader = try await service.openContent(id)
        return try await reader.read(0..<reader.length)
    }

    private func expectNothingReadable(names: [String]) throws {
        let contents = try place.contents()
        let secrets = [marker, Data(password.utf8)] + names.map { Data($0.utf8) }
        for (path, data) in contents {
            for secret in secrets { #expect(data.range(of: secret) == nil, "\(path)") }
            #expect(!names.contains { path.contains($0) }, "\(path)")
        }
        #expect(contents.values.reduce(0) { $0 + $1.count } > 13 << 20)
    }

    @MainActor @Test func importedFolderKeepsStructureAndContent() async throws {
        let sizes = [("Smlouva.pdf", 70_001), ("Deti/Prvni-kroky.mov", 9 << 20), ("Deti/Leto/Poznamka.txt", 0)]
        let root = place.directory.appending(path: "Sources/Rodinny-archiv", directoryHint: .isDirectory)
        for folder in ["Deti/Leto", "Prazdna"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        var contents: [String: Data] = [:]
        for (path, size) in sizes {
            contents[path] = try makeSource("Rodinny-archiv/\(path)", length: size).content
        }
        let service = StoredVaultService(root: place.root)
        _ = try await service.createVault(password: password)
        let browser = VaultBrowser(service: service, onLocked: {})
        await browser.importFolders([root], into: nil)

        #expect(browser.importOutcome?.originals.count == 3 && browser.importOutcome?.failures.isEmpty == true)
        for (path, content) in contents {
            var entry: CatalogEntry?
            for name in ["Rodinny-archiv"] + path.split(separator: "/").map(String.init) {
                entry = try #require(try await service.children(of: entry?.id).first { $0.name == name })
            }
            #expect(try await readAll(try #require(entry).id, from: service) == content, "\(path)")
        }
        let top = try #require(try await service.children(of: nil).first)
        #expect(try await service.children(of: top.id).map(\.name) == ["Deti", "Prazdna", "Smlouva.pdf"])
        await service.lock()
    }

    @Test func wholeLifeOfVault() async throws {
        // One file of each type; the video has four chunks, the text is empty.
        let sizes = [
            ("Dovolena-u-more.jpg", 300_000), ("Rodinny-portret.heic", 5 << 20), ("Narozeniny-babicky.mp4", 13 << 20),
            ("Prvni-kroky.mov", 4 << 20), ("Najemni-smlouva.pdf", 70_001), ("Soukrome-poznamky.txt", 0),
        ]
        let names = sizes.map(\.0) + ["Rodinne-dokumenty"]
        var contents: [FileID: Data] = [:]
        let folder: CatalogEntry
        let recoveryKey: RecoveryKeyCode
        let service = StoredVaultService(root: place.root)

        recoveryKey = try await service.createVault(password: password)
        folder = try await service.createFolder(named: "Rodinne-dokumenty", in: nil)
        for (name, size) in sizes {
            let source = try makeSource(name, length: size)
            let progress = ProgressRecorder()
            let entry = try await service.importFile(at: source.url, into: folder.id) { step in
                guard case .encrypting(let fraction) = step else {
                    Issue.record("\(step)")
                    return
                }
                progress.add(fraction)
            }
            #expect(entry.name == name)
            #expect(progress.values == progress.values.sorted() && progress.values.last == 1, "\(name)")
            contents[entry.id] = source.content
        }
        let total = Int64(sizes.reduce(0) { $0 + $1.1 })
        #expect(try await service.usage() == SealedSealUI.StorageUsage(vaultBytes: total, localBytes: total))
        try expectNothingReadable(names: names)
        await service.lock()
        try expectNothingReadable(names: names)

        await #expect(throws: VaultError.wrongPassword) { try await service.unlock(password: "wrong") }
        await #expect(throws: VaultError.locked) { try await service.children(of: folder.id) }
        try await service.unlock(password: password)
        #expect(Set(try await service.children(of: folder.id).map(\.id)) == Set(contents.keys))
        for (id, content) in contents {
            #expect(try await readAll(id, from: service) == content)
            #expect(
                try await service.status(of: id)
                    == SealedSealUI.ItemStatus(state: .onlyOnThisDevice, isKeptBySettings: true))
        }
        await service.lock()

        try await service.unlock(recoveryKey: recoveryKey, newPassword: "another long password")
        await service.lock()
        await #expect(throws: VaultError.wrongPassword) { try await service.unlock(password: password) }
        try await service.unlock(password: "another long password")

        let video = try #require(try await service.children(of: folder.id).first { $0.kind == .video })
        try await service.moveToTrash(folder.id)
        #expect(try await service.children(of: nil).isEmpty)
        #expect(try await service.trash().map(\.id) == [folder.id])
        // Only what is listed in the trash can be restored or removed.
        await #expect(throws: VaultError.itemNotFound) { try await service.deletePermanently(video.id) }
        await #expect(throws: VaultError.itemNotFound) { try await service.restore(video.id) }
        _ = try await service.restore(folder.id)

        for (id, content) in contents {
            let target = place.directory.appending(path: "export-\(try await service.item(id).name)")
            try Data("an older and longer file".utf8).write(to: target)
            try await service.export(id, to: target)
            #expect(try Data(contentsOf: target) == content)
        }

        try await service.moveToTrash(video.id)
        try await service.deletePermanently(video.id)
        await #expect(throws: VaultError.itemNotFound) { try await service.openContent(video.id) }
        #expect(try await service.children(of: folder.id).count == 5)
    }

    /// There is no upload yet, so the only copy is here and even a cache limit of 0 must not delete anything.
    @Test(arguments: [true, false])
    func noCacheLimitDeletesAnything(keepEverythingLocal: Bool) async throws {
        let service = StoredVaultService(
            root: place.root, hasher: Argon2idHasher(),
            configuration: StorageConfiguration(cacheLimitBytes: 0, keepEverythingLocal: keepEverythingLocal))
        _ = try await service.createVault(password: password)
        #expect(try await service.usage() == SealedSealUI.StorageUsage(vaultBytes: 0, localBytes: 0))
        let folder = try await service.createFolder(named: "A", in: nil)
        var contents: [FileID: Data] = [:]
        for (name, length) in [("a.mov", 13 << 20), ("b.heic", 5 << 20), ("c.jpg", 300_000), ("d.txt", 0)] {
            let source = try makeSource(name, length: length)
            let entry = try await service.importFile(at: source.url, into: folder.id) { _ in }
            contents[entry.id] = source.content
        }
        let total = Int64(contents.values.reduce(0) { $0 + $1.count })
        let stored = try storedChunks()
        // Four chunks of the video, two of the picture and one of each small file.
        #expect(stored.count == 8)

        // Twice, because the limit is applied when a vault is opened and when a reader or the trash lets go of a file.
        for _ in 0..<2 {
            await service.lock()
            try await service.unlock(password: password)
            for (id, content) in contents {
                #expect(try await readAll(id, from: service) == content)
                #expect(
                    try await service.status(of: id)
                        == SealedSealUI.ItemStatus(
                            state: .onlyOnThisDevice, isKeptBySettings: keepEverythingLocal))
            }
            try await service.moveToTrash(folder.id)
            _ = try await service.restore(folder.id)
            #expect(try await service.usage() == SealedSealUI.StorageUsage(vaultBytes: total, localBytes: total))
        }
        await service.lock()
        #expect(try storedChunks() == stored)
    }

    private func storedChunks() throws -> Set<String> {
        let chunks = place.root.appending(path: "chunks")
        return Set(try FileManager.default.subpathsOfDirectory(atPath: chunks.path).filter { $0.contains("/") })
    }

    // MARK: Reading

    private struct OpenVault {
        let service: StoredVaultService
        let entry: CatalogEntry
        let content: Data
    }

    private func openVault(length: Int) async throws -> OpenVault {
        let service = StoredVaultService(root: place.root)
        _ = try await service.createVault(password: password)
        let source = try makeSource("a.mov", length: length)
        let entry = try await service.importFile(at: source.url, into: nil) { _ in }
        return OpenVault(service: service, entry: entry, content: source.content)
    }

    @Test func thumbnailsAreReadOnlyWhileUnlocked() async throws {
        let service = StoredVaultService(root: place.root, hasher: FastHasher())
        _ = try await service.createVault(password: password)
        let context = try #require(
            CGContext(
                data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.8, green: 0.2, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 900))
        let photo = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(photo, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(target))
        let (url, _) = try makeSource("a.jpg", length: 10)
        try (photo as Data).write(to: url)
        let entry = try await service.importFile(at: url, into: nil) { _ in }
        let text = try await service.importFile(at: makeSource("b.txt", length: 10).url, into: nil) { _ in }
        // Its content is random, so no picture can be made of it.
        let broken = try await service.importFile(at: makeSource("c.jpg", length: 5000).url, into: nil) { _ in }

        let thumbnail = try #require(try await service.thumbnail(of: entry.id))
        let source = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 512 && image.height == 384)
        #expect(try await service.thumbnail(of: text.id) == nil)
        #expect(try await service.thumbnail(of: broken.id) == nil)
        for (path, data) in try place.contents() { #expect(data.range(of: thumbnail) == nil, "\(path)") }

        await service.lock()
        await #expect(throws: VaultError.locked) { try await service.thumbnail(of: entry.id) }
        try await service.unlock(password: password)
        #expect(try await service.thumbnail(of: entry.id) == thumbnail)
    }

    @Test func rangesAcrossChunks() async throws {
        let vault = try await openVault(length: 9 << 20)
        let (service, entry) = (vault.service, vault.entry)
        let content = vault.content
        let reader = try await service.openContent(entry.id)
        let chunk = 4 << 20
        for range in [0..<1, chunk - 1..<chunk + 1, 5..<9 << 20, (9 << 20) - 1..<9 << 20, 3..<3] {
            #expect(try await reader.read(Int64(range.lowerBound)..<Int64(range.upperBound)) == content[range])
        }
        await #expect(throws: VaultError.invalidRange) { try await reader.read(0..<Int64(content.count + 1)) }
        await #expect(throws: VaultError.invalidRange) { try await reader.read(-1..<1) }
    }

    /// Small reads must not decrypt the chunk again, and nothing decrypted may outlive the lock.
    @Test func chunksAreKeptOnlyWhileUnlocked() async throws {
        let vault = try await openVault(length: 5 << 20)
        let (service, entry) = (vault.service, vault.entry)
        let content = vault.content
        let reader = try await service.openContent(entry.id)
        #expect(try await reader.read(0..<10) == content[0..<10])
        try FileManager.default.removeItem(at: place.root.appending(path: "chunks"))
        #expect(try await reader.read(100..<200) == content[100..<200])
        await #expect(throws: VaultError.contentNotLocal) { try await reader.read((4 << 20)..<(4 << 20) + 1) }
        #expect(
            try await service.status(of: entry.id) == SealedSealUI.ItemStatus(state: .missing, isKeptBySettings: true))

        await service.lock()
        await #expect(throws: VaultError.locked) { try await reader.read(100..<200) }
        await #expect(throws: VaultError.locked) { try await reader.read(0..<0) }
        try await service.unlock(password: password)
        await #expect(throws: VaultError.locked) { try await reader.read(100..<200) }
    }

    /// A class, because the older compiler in CI does not let the closures of a task group share a local `Mutex`.
    private final class Decryptions: Sendable {
        private let indexes = Mutex<[Int]>([])
        var all: [Int] { indexes.withLock { $0 } }
        func add(_ index: Int) { indexes.withLock { $0.append(index) } }
    }

    @Test func cacheKeepsFourChunksUsedLast() async throws {
        let cache = ChunkCache()
        let (first, second) = (UUID(), UUID())
        let decryptions = Decryptions()
        func read(_ index: Int, _ reader: UUID) async throws {
            _ = try await cache.chunk(index, of: reader) {
                decryptions.add(index)
                return Data([UInt8(index)])
            }
        }
        for index in [0, 1, 2, 3, 0, 4, 0, 1] { try await read(index, first) }
        #expect(decryptions.all == [0, 1, 2, 3, 4, 1])
        #expect(cache.count == ChunkCache.capacity && cache.count == 4)
        try await read(0, second)
        cache.removeAll(of: first)
        #expect(cache.count == 1)
        cache.close()
        #expect(cache.isEmpty)
        await #expect(throws: VaultError.locked) { try await read(0, second) }
    }

    @Test func chunkIsDecryptedOnceForAll() async throws {
        let cache = ChunkCache()
        let reader = UUID()
        let decryptions = Decryptions()
        try await withThrowingTaskGroup { group in
            for _ in 0..<20 {
                group.addTask {
                    try await cache.chunk(0, of: reader) {
                        decryptions.add(0)
                        return Data([7])
                    }
                }
            }
            for try await data in group { #expect(data == Data([7])) }
        }
        #expect(decryptions.all == [0])
        // A failure is not kept.
        await #expect(throws: VaultError.contentNotLocal) {
            try await cache.chunk(1, of: reader) { throw VaultError.contentNotLocal }
        }
        #expect(try await cache.chunk(1, of: reader) { Data([8]) } == Data([8]))
    }

    /// The vault locks while a chunk is being decrypted.
    @Test func nothingIsKeptAfterLock() async {
        let cache = ChunkCache()
        await #expect(throws: VaultError.locked) {
            try await cache.chunk(0, of: UUID()) {
                cache.close()
                return Data([7])
            }
        }
        #expect(cache.isEmpty)
    }

    // MARK: Failures

    @Test func failedExportLeavesNoReadablePart() async throws {
        let vault = try await openVault(length: 9 << 20)
        let (service, entry) = (vault.service, vault.entry)
        let chunks = place.root.appending(path: "chunks")
        let directory = try #require(try FileManager.default.contentsOfDirectory(atPath: chunks.path).first)
        let target = place.directory.appending(path: "export.mov")
        let original = Data("an older file".utf8)

        // A damage in the middle is found only during the export.
        let last = chunks.appending(path: "\(directory)/2")
        var sealed = try Data(contentsOf: last)
        sealed[sealed.count - 1] ^= 1
        try sealed.write(to: last)
        await #expect(throws: VaultError.contentDamaged(chunk: 2)) { try await service.export(entry.id, to: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))

        // With a missing beginning the existing file is not touched.
        try FileManager.default.removeItem(at: chunks.appending(path: "\(directory)/0"))
        try original.write(to: target)
        await #expect(throws: VaultError.contentNotLocal) { try await service.export(entry.id, to: target) }
        #expect(try Data(contentsOf: target) == original)
        #expect(
            try await service.status(of: entry.id)
                == SealedSealUI.ItemStatus(state: .missing, isKeptBySettings: true))
        let missing = place.directory.appending(path: "missing/export.mov")
        await #expect(throws: (any Error).self) { try await service.export(entry.id, to: missing) }
    }

    #if os(macOS)
    /// A program that came from the internet must be checked by the Mac also after it was in the vault. The tests do not
    /// run in a sandbox, so nothing is marked by the system.
    @Test(arguments: ["Installer.pkg", "Tool", "photo.jpg"]) func exportedFileIsQuarantined(name: String) async throws {
        let service = StoredVaultService(root: place.root)
        _ = try await service.createVault(password: password)
        let source = try makeSource(name, length: 5 << 20)
        let entry = try await service.importFile(at: source.url, into: nil) { _ in }
        // A new file and one that is replaced.
        for number in 0..<2 {
            let target = place.directory.appending(path: "export-\(number)")
            if number == 1 { try Data("an older file".utf8).write(to: target) }
            #expect(getxattr(target.path, "com.apple.quarantine", nil, 0, 0, 0) < 0)
            try await service.export(entry.id, to: target)
            #expect(getxattr(target.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
            #expect(try Data(contentsOf: target) == source.content)
        }
    }

    /// A mark that is already there says more than ours.
    @Test func earlierQuarantineStays() async throws {
        let service = StoredVaultService(root: place.root)
        _ = try await service.createVault(password: password)
        let entry = try await service.importFile(at: try makeSource("a.zip", length: 10).url, into: nil) { _ in }
        let target = place.directory.appending(path: "export")
        try Data().write(to: target)
        let mark = Data("0083;00000000;Made up;".utf8)
        try #require(
            mark.withUnsafeBytes { setxattr(target.path, "com.apple.quarantine", $0.baseAddress, 22, 0, 0) } == 0)
        try await service.export(entry.id, to: target)
        var stored = Data(count: 200)
        let length = stored.withUnsafeMutableBytes {
            getxattr(target.path, "com.apple.quarantine", $0.baseAddress, 200, 0, 0)
        }
        #expect(stored.prefix(max(length, 0)) == mark)
    }
    #endif

    @Test func lockAndCancellationEndImport() async throws {
        let service = StoredVaultService(root: place.root)
        _ = try await service.createVault(password: password)
        let source = try makeSource("a.mov", length: 13 << 20).url

        let locked = HeldImport()
        let importing = Task(executorPreference: locked) {
            try await service.importFile(at: source, into: nil) {
                if $0 != .encrypting(0) { locked.holdAtFirstChunk() }
            }
        }
        await locked.waitUntilHeld()
        await service.lock()
        locked.release()
        await #expect(throws: VaultError.locked) { try await importing.value }

        try await service.unlock(password: password)
        let cancelled = HeldImport()
        let cancelling = Task(executorPreference: cancelled) {
            try await service.importFile(at: source, into: nil) {
                if $0 != .encrypting(0) { cancelled.holdAtFirstChunk() }
            }
        }
        await cancelled.waitUntilHeld()
        cancelling.cancel()
        cancelled.release()
        await #expect(throws: CancellationError.self) { try await cancelling.value }
        #expect(try await service.children(of: nil).isEmpty)
        #expect(try await service.usage() == SealedSealUI.StorageUsage(vaultBytes: 0, localBytes: 0))
    }
}

/// Runs one import on a thread of its own and holds it after the first chunk, until the test has acted.
///
/// Holding a thread of the cooperative pool instead could leave none for the test on a machine with few cores.
private final class HeldImport: TaskExecutor {
    private let queue = DispatchQueue(label: "EndToEndTests.import")
    private let gate = DispatchSemaphore(value: 0)
    private let (held, continuation) = AsyncStream.makeStream(of: Void.self)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }

    /// To be called only from the progress of the import on this thread.
    func holdAtFirstChunk() {
        dispatchPrecondition(condition: .onQueue(queue))
        continuation.yield()
        gate.wait()
        // The next chunks go through.
        gate.signal()
    }

    func waitUntilHeld() async {
        for await _ in held { return }
    }

    func release() { gate.signal() }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Double] = []
    var values: [Double] { lock.withLock { recorded } }
    func add(_ value: Double) { lock.withLock { recorded.append(value) } }
}
