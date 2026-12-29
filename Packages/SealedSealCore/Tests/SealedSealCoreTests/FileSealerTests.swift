import Foundation
import Testing

@testable import SealedSealCore

/// Made-up content; the period 251 is a prime, so no two neighboring chunks are the same.
private func pattern(_ range: Range<Int>) -> Data {
    // Whole periods are appended at once; mapping megabytes byte by byte takes seconds in a debug build.
    let period = Data((0..<251).map { UInt8((range.lowerBound + $0) % 251) })
    var data = Data(capacity: range.count + period.count)
    while data.count < range.count { data.append(period) }
    return data.prefix(range.count)
}

private func withTemporaryFile<T>(_ content: Data, _ body: (URL) throws -> T) throws -> T {
    let url = FileManager.default.temporaryDirectory.appending(path: "sealedseal-test-\(UUID().uuidString)")
    try content.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(url)
}

private func sealPattern(length: Int, chunkSize: Int) throws -> (layout: ChunkLayout, chunks: [Int: Data]) {
    try withTemporaryFile(pattern(0..<length)) { url in
        var chunks: [Int: Data] = [:]
        let layout = try FileSealer(cipher: cipher(), chunkSize: chunkSize).seal(contentsOf: url) { index, chunk in
            #expect(index == chunks.count)
            chunks[index] = chunk
        }
        return (layout, chunks)
    }
}

private func roundTrip(length: Int, chunkSize: Int) throws -> (layout: ChunkLayout, data: Data) {
    let (layout, chunks) = try sealPattern(length: length, chunkSize: chunkSize)
    #expect(chunks.count == layout.chunkCount)
    let data = try FileOpener(cipher: cipher(), layout: layout)
        .read(range: 0..<Int64(length)) { try #require(chunks[$0]) }
    return (layout, data)
}

@Test(arguments: [0, 1, 1023, 1024, 1025, 4096, 5000])
func roundTripsEveryLength(length: Int) throws {
    let (layout, data) = try roundTrip(length: length, chunkSize: 1024)
    #expect(data.count == length)
    #expect(data == pattern(0..<length))
    #expect(layout == ChunkLayout(chunkSize: 1024, plaintextLength: Int64(length)))
    #expect(layout.chunkCount == max(1, (length + 1023) / 1024))
}

@Test func largerThanOneDefaultChunkRoundTrips() throws {
    let length = 2 * ChunkLayout.defaultChunkSize + 12_345
    let (layout, data) = try roundTrip(length: length, chunkSize: ChunkLayout.defaultChunkSize)
    #expect(layout.chunkCount == 3)
    #expect(data == pattern(0..<length))
}

@Test func emptyFileHasOneAuthenticatedChunk() throws {
    let (layout, chunks) = try sealPattern(length: 0, chunkSize: 1024)
    #expect(chunks[0]?.count == ChunkCipher.overhead)
    #expect(try FileOpener(cipher: cipher(), layout: layout).open(chunk: #require(chunks[0]), index: 0) == Data())
}

/// Bytes far ahead are changed while the first chunk is being emitted; a file loaded at once would miss the change.
@Test func sealReadsTheSourceChunkByChunk() throws {
    let changed = Data(repeating: 0xFF, count: 1024)
    try withTemporaryFile(pattern(0..<8192)) { url in
        var chunks: [Int: Data] = [:]
        let layout = try FileSealer(cipher: cipher(), chunkSize: 1024).seal(contentsOf: url) { index, chunk in
            chunks[index] = chunk
            guard index == 0 else { return }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seek(toOffset: 5 * 1024)
            try handle.write(contentsOf: changed)
            try handle.close()
        }
        #expect(try FileOpener(cipher: cipher(), layout: layout).open(chunk: #require(chunks[5]), index: 5) == changed)
    }
}

@Test func layoutMath() {
    let l = ChunkLayout(chunkSize: 1024, plaintextLength: 2500)
    #expect(l.chunkCount == 3)
    #expect(l.chunkIndex(forOffset: 1023) == 0)
    #expect(l.chunkIndex(forOffset: 1024) == 1)
    #expect(l.plaintextRange(ofChunk: 2) == 2048..<2500)
    #expect(l.isFinal(2) && !l.isFinal(1))
}

@Test func exactMultipleEndsWithFullFinalChunk() {
    let l = ChunkLayout(chunkSize: 1024, plaintextLength: 2048)
    #expect(l.chunkCount == 2)
    #expect(l.plaintextRange(ofChunk: 1) == 1024..<2048)
}

@Test func emptyFileLayout() {
    let l = ChunkLayout(plaintextLength: 0)
    #expect(l.chunkSize == 4 * 1024 * 1024)
    #expect(l.chunkCount == 1)
    #expect(l.plaintextRange(ofChunk: 0) == 0..<0)
    #expect(l.isFinal(0))
}

@Test func partialRangeFetchesOnlyNeededChunks() throws {
    let (layout, chunks) = try sealPattern(length: 5000, chunkSize: 1024)
    let opener = try FileOpener(cipher: cipher(), layout: layout)
    func read(_ range: Range<Int>) throws -> (data: Data, fetched: [Int]) {
        var fetched: [Int] = []
        let data = try opener.read(range: Int64(range.lowerBound)..<Int64(range.upperBound)) { index in
            fetched.append(index)
            return try #require(chunks[index])
        }
        return (data, fetched)
    }
    // Range → chunks it touches: inside, exactly one chunk, one byte at a boundary, the end, nothing.
    let cases: [(Range<Int>, [Int])] = [
        (1500..<2600, [1, 2]), (1024..<2048, [1]), (2047..<2049, [1, 2]), (4999..<5000, [4]), (1024..<1024, []),
    ]
    for (range, expected) in cases {
        let (data, fetched) = try read(range)
        #expect(fetched == expected)
        #expect(data == pattern(range))
    }
}

@Test func missingLastChunkIsTruncation() throws {
    let (layout, chunks) = try sealPattern(length: 3000, chunkSize: 1024)
    #expect(layout.chunkCount == 3)
    let shortened = ChunkLayout(chunkSize: 1024, plaintextLength: 2048)
    #expect(shortened.chunkCount == 2)
    let opener = try FileOpener(cipher: cipher(), layout: shortened)
    #expect(throws: CoreError.authenticationFailed) { try opener.open(chunk: #require(chunks[1]), index: 1) }
    #expect(throws: CoreError.authenticationFailed) {
        try opener.read(range: 1024..<2048) { try #require(chunks[$0]) }
    }
}

@Test func swappedChunksAreRejected() throws {
    var (layout, chunks) = try sealPattern(length: 3000, chunkSize: 1024)
    (chunks[0], chunks[1]) = (chunks[1], chunks[0])
    let opener = try FileOpener(cipher: cipher(), layout: layout)
    #expect(throws: CoreError.authenticationFailed) {
        try opener.read(range: 0..<3000) { try #require(chunks[$0]) }
    }
}

@Test func chunkOfUnexpectedLengthIsMalformed() throws {
    let layout = ChunkLayout(chunkSize: 1024, plaintextLength: 1500)
    let short = try cipher().seal(Data(count: 1000), index: 0, isFinal: false)
    #expect(throws: CoreError.malformed) {
        try FileOpener(cipher: cipher(), layout: layout).open(chunk: short, index: 0)
    }
}

@Test func futureChunkVersionIsReported() throws {
    var (layout, chunks) = try sealPattern(length: 10, chunkSize: 1024)
    chunks[0]?[0] = 2
    #expect(throws: CoreError.unsupportedVersion(2)) {
        try FileOpener(cipher: cipher(), layout: layout).read(range: 0..<10) { try #require(chunks[$0]) }
    }
}

@Test(arguments: [-1, 2, Int.min, Int.max])
func chunkIndexOutsideTheFileIsMalformed(index: Int) throws {
    let (layout, chunks) = try sealPattern(length: 2048, chunkSize: 1024)
    #expect(throws: CoreError.malformed) {
        try FileOpener(cipher: cipher(), layout: layout).open(chunk: #require(chunks[0]), index: index)
    }
}

@Test(arguments: [-1..<10, 0..<2049, 3000..<3000, 0..<Int64.max, Int64.min..<0])
func rangeOutsideTheFileIsMalformed(range: Range<Int64>) throws {
    let opener = try FileOpener(cipher: cipher(), layout: ChunkLayout(chunkSize: 1024, plaintextLength: 2048))
    #expect(throws: CoreError.malformed) {
        try opener.read(range: range) { _ in
            Issue.record("Nothing may be fetched for an invalid range")
            return Data()
        }
    }
}

@Test(arguments: [0, -1, Int.min])
func nonsensicalChunkSizeIsMalformed(chunkSize: Int) throws {
    try withTemporaryFile(pattern(0..<10)) { url in
        _ = #expect(throws: CoreError.malformed) {
            try FileSealer(cipher: cipher(), chunkSize: chunkSize).seal(contentsOf: url) { _, _ in }
        }
    }
    let layout = ChunkLayout(chunkSize: chunkSize, plaintextLength: 10)
    let opener = try FileOpener(cipher: cipher(), layout: layout)
    #expect(throws: CoreError.malformed) { try opener.open(chunk: Data(count: 64), index: 0) }
    #expect(throws: CoreError.malformed) { try opener.read(range: 0..<10) { _ in Data() } }
    let encoded = try JSONEncoder().encode(layout)
    #expect(throws: CoreError.malformed) { try JSONDecoder().decode(ChunkLayout.self, from: encoded) }
}

@Test func negativeLengthIsMalformed() throws {
    let opener = try FileOpener(cipher: cipher(), layout: ChunkLayout(plaintextLength: -1))
    #expect(throws: CoreError.malformed) { try opener.open(chunk: Data(count: 64), index: 0) }
}

@Test func hugeChunkSizeDoesNotOverflow() throws {
    let (layout, data) = try roundTrip(length: 5000, chunkSize: .max)
    #expect(layout.chunkCount == 1)
    #expect(data == pattern(0..<5000))
}

@Test func layoutCodingRoundTrips() throws {
    let layout = ChunkLayout(chunkSize: 1024, plaintextLength: 2500)
    #expect(try JSONDecoder().decode(ChunkLayout.self, from: JSONEncoder().encode(layout)) == layout)
}

@Test func errorFromEmitStopsSealing() throws {
    struct Stop: Error {}
    try withTemporaryFile(pattern(0..<3000)) { url in
        var emitted = 0
        #expect(throws: Stop.self) {
            try FileSealer(cipher: cipher(), chunkSize: 1024).seal(contentsOf: url) { _, _ in
                emitted += 1
                throw Stop()
            }
        }
        #expect(emitted == 1)
    }
}
