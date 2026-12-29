import Foundation

/// How a file is split into chunks. All chunks are full except the last one; an empty file has one empty chunk.
///
/// `init` does not check its values, `FileOpener` and decoding do. The computed properties and methods
/// require a positive chunk size and a non-negative length.
public struct ChunkLayout: Sendable, Equatable, Codable {
    public static let defaultChunkSize = 4 * 1024 * 1024

    public let chunkSize: Int
    public let plaintextLength: Int64

    public init(chunkSize: Int = defaultChunkSize, plaintextLength: Int64) {
        self.chunkSize = chunkSize
        self.plaintextLength = plaintextLength
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chunkSize = try container.decode(Int.self, forKey: .chunkSize)
        plaintextLength = try container.decode(Int64.self, forKey: .plaintextLength)
        guard isValid else { throw CoreError.malformed }
    }

    var isValid: Bool { chunkSize > 0 && plaintextLength >= 0 }

    public var chunkCount: Int {
        plaintextLength == 0 ? 1 : chunkIndex(forOffset: plaintextLength - 1) + 1
    }

    public func chunkIndex(forOffset offset: Int64) -> Int {
        Int(offset / Int64(chunkSize))
    }

    /// The position of a chunk in the file; `index` must be in `0..<chunkCount`.
    public func plaintextRange(ofChunk index: Int) -> Range<Int64> {
        let start = Int64(index) * Int64(chunkSize)
        return start..<(start + min(Int64(chunkSize), plaintextLength - start))
    }

    public func isFinal(_ index: Int) -> Bool {
        index == chunkCount - 1
    }
}

/// Encrypts a file chunk by chunk, so the whole file is never in memory.
public struct FileSealer: Sendable {
    private let cipher: ChunkCipher
    private let chunkSize: Int

    public init(cipher: ChunkCipher, chunkSize: Int = ChunkLayout.defaultChunkSize) {
        self.cipher = cipher
        self.chunkSize = chunkSize
    }

    /// Reads the source and passes the sealed chunks to `emit` in order. At most two readable chunks are held at once:
    /// the next one is read ahead to find out whether the current one is final.
    public func seal(
        contentsOf url: URL, emit: (_ index: Int, _ sealedChunk: Data) throws -> Void
    ) throws -> ChunkLayout {
        guard chunkSize > 0 else { throw CoreError.malformed }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var length: Int64 = 0
        var index = 0
        var current = try readChunk(from: handle)
        while true {
            // A chunk that is not full ended at the end of the file.
            let next = current.count == chunkSize ? try readChunk(from: handle) : Data()
            try emit(index, cipher.seal(current, index: UInt64(index), isFinal: next.isEmpty))
            length += Int64(current.count)
            if next.isEmpty { break }
            current = next
            index += 1
        }
        return ChunkLayout(chunkSize: chunkSize, plaintextLength: length)
    }

    /// Returns a full chunk, or less only at the end of the file.
    private func readChunk(from handle: FileHandle) throws -> Data {
        var chunk = Data()
        while chunk.count < chunkSize {
            // One read is capped, so a huge chunk size does not allocate a huge buffer. The pool releases
            // the buffers of `FileHandle` right away instead of after the whole file.
            let count = min(chunkSize - chunk.count, ChunkLayout.defaultChunkSize)
            guard let part = try autoreleasepool(invoking: { try handle.read(upToCount: count) }), !part.isEmpty
            else { break }
            chunk.append(part)
        }
        return chunk
    }
}

/// Decrypts chunks of one file and reads any part of it.
public struct FileOpener: Sendable {
    private let cipher: ChunkCipher
    private let layout: ChunkLayout

    public init(cipher: ChunkCipher, layout: ChunkLayout) {
        self.cipher = cipher
        self.layout = layout
    }

    public func open(chunk: Data, index: Int) throws -> Data {
        guard layout.isValid, index >= 0, index < layout.chunkCount else { throw CoreError.malformed }
        let plaintext = try cipher.open(chunk, index: UInt64(index), isFinal: layout.isFinal(index))
        let expected = layout.plaintextRange(ofChunk: index)
        guard Int64(plaintext.count) == expected.upperBound - expected.lowerBound else { throw CoreError.malformed }
        return plaintext
    }

    /// Returns the given part of the file and fetches only the chunks it touches; an empty range fetches nothing.
    public func read(range: Range<Int64>, fetch: (_ index: Int) throws -> Data) throws -> Data {
        guard layout.isValid, range.lowerBound >= 0, range.upperBound <= layout.plaintextLength else {
            throw CoreError.malformed
        }
        guard !range.isEmpty else { return Data() }
        var result = Data()
        let first = layout.chunkIndex(forOffset: range.lowerBound)
        let last = layout.chunkIndex(forOffset: range.upperBound - 1)
        for index in first...last {
            let plaintext = try open(chunk: fetch(index), index: index)
            let start = layout.plaintextRange(ofChunk: index).lowerBound
            let wanted = range.clamped(to: start..<(start + Int64(plaintext.count)))
            result.append(plaintext[Int(wanted.lowerBound - start)..<Int(wanted.upperBound - start)])
        }
        return result
    }
}
