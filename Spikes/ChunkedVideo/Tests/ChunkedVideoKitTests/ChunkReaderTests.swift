import CryptoKit
import Foundation
import Testing

@testable import ChunkedVideoKit

/// Uses a chunk size of 1000 bytes and made-up random data.
struct ChunkReaderTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func makeStore(size: Int) throws -> (SealedStore, Data) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let plain = Data((0..<size).map { _ in UInt8.random(in: 0...255) })
        let file = folder.appendingPathComponent("plain")
        try plain.write(to: file)
        let store = try SealedStore.seal(
            file: file, into: folder.appendingPathComponent("sealed"), key: SymmetricKey(size: .bits256),
            chunkSize: 1000)
        return (store, plain)
    }

    @Test(arguments: [0..<1, 0..<4500, 999..<1001, 1000..<2000, 3500..<4500, 4499..<9999])
    func readsAnyRange(range: Range<Int>) throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, plain) = try makeStore(size: 4500)
        #expect(store.chunkCount == 5)
        var result = Data()
        try ChunkReader(store: store, link: nil).read(range, pieceSize: 300) { result += $0 }
        #expect(result == plain[range.clamped(to: 0..<4500)])
    }

    @Test func refusesDamagedSwappedAndMissingChunks() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, _) = try makeStore(size: 4000)
        var bytes = try Data(contentsOf: store.url(1))
        bytes[500] ^= 1
        try bytes.write(to: store.url(1))
        try Data(contentsOf: store.url(0)).write(to: store.url(2))
        try FileManager.default.removeItem(at: store.url(3))
        let reader = ChunkReader(store: store, link: nil)
        #expect(throws: ChunkError.damaged(1)) { try reader.chunk(1) }
        #expect(throws: ChunkError.damaged(2)) { try reader.chunk(2) }
        #expect(throws: ChunkError.missing(3)) { try reader.chunk(3) }
        #expect(try reader.chunk(0).count == 1000)
    }

    @Test func keepsOnlyTheLastChunksInMemory() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, _) = try makeStore(size: 4000)
        let reader = ChunkReader(store: store, link: nil, cachedChunks: 2)
        for index in [0, 1, 0, 2, 0, 1] { _ = try reader.chunk(index) }
        #expect(reader.fetched == [0, 1, 2, 1])
    }

    @Test func linkTakesLatencyPlusTransferTimeAndCanBeCancelled() throws {
        let link = SimulatedLink(latency: 0.1, bitsPerSecond: 8_000_000)
        let clock = ContinuousClock()
        let full = try clock.measure { try link.transfer(bytes: 200_000) { false } }
        #expect(full >= .milliseconds(295) && full < .milliseconds(600))
        let start = Date()
        #expect(throws: ChunkError.cancelled) {
            try link.transfer(bytes: 10_000_000) { Date().timeIntervalSince(start) > 0.15 }
        }
        #expect(Date().timeIntervalSince(start) < 1)
    }
}
