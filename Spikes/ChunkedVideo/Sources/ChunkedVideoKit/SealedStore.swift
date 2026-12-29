import CryptoKit
import Foundation

public enum ChunkError: Error, Equatable {
    case missing(Int)
    case damaged(Int)
    case cancelled
}

/// Spike-only encrypted container: a directory with one AES-256-GCM sealed file per 4 MiB chunk.
/// This is not the vault format; the key exists only in memory.
public struct SealedStore: Sendable {
    public static let defaultChunkSize = 4 << 20
    /// 12-byte nonce and 16-byte tag stored with every chunk.
    static let overhead = 28

    public let directory: URL
    public let key: SymmetricKey
    public let plainSize: Int
    public let chunkSize: Int

    public init(directory: URL, key: SymmetricKey, plainSize: Int, chunkSize: Int = defaultChunkSize) {
        self.directory = directory
        self.key = key
        self.plainSize = plainSize
        self.chunkSize = chunkSize
    }

    public var chunkCount: Int { (plainSize + chunkSize - 1) / chunkSize }

    public func url(_ index: Int) -> URL { directory.appendingPathComponent("\(index).chunk") }

    public func sealedSize(_ index: Int) -> Int {
        min(chunkSize, plainSize - index * chunkSize) + Self.overhead
    }

    /// Binds a chunk to its position and to the size of the whole file, so chunks cannot be swapped.
    private func authenticatedData(_ index: Int) -> Data {
        Data("spike-chunk:\(index):\(plainSize):\(chunkSize)".utf8)
    }

    public func readSealed(_ index: Int) throws -> Data {
        guard let file = try? FileHandle(forReadingFrom: url(index)) else { throw ChunkError.missing(index) }
        defer { try? file.close() }
        // Bypass the page cache, so that the local source is really read from the disk.
        _ = fcntl(file.fileDescriptor, F_NOCACHE, 1)
        return try file.readToEnd() ?? Data()
    }

    public func open(_ sealed: Data, index: Int) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            return try AES.GCM.open(box, using: key, authenticating: authenticatedData(index))
        } catch {
            throw ChunkError.damaged(index)
        }
    }

    /// Encrypts a file into `directory`, one chunk in memory at a time.
    public static func seal(
        file: URL, into directory: URL, key: SymmetricKey, chunkSize: Int = defaultChunkSize
    ) throws -> SealedStore {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let size = Int(try input.seekToEnd())
        try input.seek(toOffset: 0)
        let store = SealedStore(directory: directory, key: key, plainSize: size, chunkSize: chunkSize)
        for index in 0..<store.chunkCount {
            try autoreleasepool {
                let plain = try input.read(upToCount: chunkSize) ?? Data()
                let box = try AES.GCM.seal(plain, using: key, authenticating: store.authenticatedData(index))
                FileManager.default.createFile(atPath: store.url(index).path, contents: nil)
                let output = try FileHandle(forWritingTo: store.url(index))
                _ = fcntl(output.fileDescriptor, F_NOCACHE, 1)
                try output.write(contentsOf: box.combined!)
                try output.close()
            }
        }
        return store
    }
}

/// Simulated cloud connection: every chunk waits `latency`, then all transfers share `bitsPerSecond`.
public final class SimulatedLink: @unchecked Sendable {
    public let latency: TimeInterval
    public let bitsPerSecond: Double
    private let lock = NSLock()
    private var freeAt = Date.distantPast

    public init(latency: TimeInterval, bitsPerSecond: Double) {
        self.latency = latency
        self.bitsPerSecond = bitsPerSecond
    }

    /// Blocks as long as the transfer would take; stops early when the caller no longer needs it.
    func transfer(bytes: Int, isCancelled: () -> Bool) throws {
        try wait(until: Date().addingTimeInterval(latency), isCancelled)
        var left = bytes
        while left > 0 {
            let slice = min(left, 64 << 10)
            let end = lock.withLock {
                freeAt = max(freeAt, Date()).addingTimeInterval(Double(slice * 8) / bitsPerSecond)
                return freeAt
            }
            try wait(until: end, isCancelled)
            left -= slice
        }
    }

    private func wait(until end: Date, _ isCancelled: () -> Bool) throws {
        while true {
            if isCancelled() { throw ChunkError.cancelled }
            let left = end.timeIntervalSinceNow
            if left <= 0 { return }
            Thread.sleep(forTimeInterval: min(left, 0.02))
        }
    }
}

/// Fetches and decrypts chunks on demand and keeps the last few decrypted ones in memory only.
public final class ChunkReader: @unchecked Sendable {
    public let store: SealedStore
    private let link: SimulatedLink?
    private let capacity: Int
    private let condition = NSCondition()
    private var cache: [(index: Int, data: Data)] = []
    private var inFlight: Set<Int> = []
    private var log: [Int] = []

    /// `link` nil means chunks on the local disk.
    public init(store: SealedStore, link: SimulatedLink?, cachedChunks: Int = 4) {
        self.store = store
        self.link = link
        self.capacity = cachedChunks
    }

    /// Indices of all chunks fetched and decrypted so far, in order, including repeated ones.
    public var fetched: [Int] {
        condition.lock()
        defer { condition.unlock() }
        return log
    }

    public func chunk(_ index: Int, isCancelled: () -> Bool = { false }) throws -> Data {
        condition.lock()
        while true {
            if let hit = cache.firstIndex(where: { $0.index == index }) {
                let entry = cache.remove(at: hit)
                cache.append(entry)
                condition.unlock()
                return entry.data
            }
            if isCancelled() {
                condition.unlock()
                throw ChunkError.cancelled
            }
            if !inFlight.contains(index) { break }
            // Another request is fetching it. If that one is cancelled, the loop fetches the chunk itself.
            condition.wait(until: Date().addingTimeInterval(0.02))
        }
        inFlight.insert(index)
        condition.unlock()

        let result = Result {
            try link?.transfer(bytes: store.sealedSize(index), isCancelled: isCancelled)
            return try store.open(try store.readSealed(index), index: index)
        }

        condition.lock()
        defer { condition.unlock() }
        inFlight.remove(index)
        condition.broadcast()
        let data = try result.get()
        log.append(index)
        cache.append((index, data))
        if cache.count > capacity { cache.removeFirst() }
        return data
    }

    /// Passes the bytes of `range` to `deliver` in pieces that never cross a chunk boundary.
    public func read(
        _ range: Range<Int>, pieceSize: Int = 1 << 20, isCancelled: () -> Bool = { false },
        deliver: (Data) -> Void
    ) throws {
        var offset = range.lowerBound
        let end = min(range.upperBound, store.plainSize)
        while offset < end {
            if isCancelled() { throw ChunkError.cancelled }
            let index = offset / store.chunkSize
            let data = try chunk(index, isCancelled: isCancelled)
            let start = offset - index * store.chunkSize
            let count = min(pieceSize, data.count - start, end - offset)
            deliver(data.subdata(in: start..<start + count))
            offset += count
        }
    }
}
