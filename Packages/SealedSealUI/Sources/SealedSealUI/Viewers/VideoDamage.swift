import AVFoundation
import SealedSealCore

/// Finds out what to leave out of a video when a part of its file is damaged. It uses only the healthy index of the
/// video and positions in the file, never the damaged data.
enum VideoDamage {
    /// The time that cannot be shown without the damaged bytes: from the first sample in them to the next key frame
    /// behind them, because the pictures between depend on the damaged ones. Without such a key frame it lasts to the
    /// end of the video. `nil` when the bytes hold no sample.
    @concurrent static func gap(from bytes: Range<Int64>, in asset: AVURLAsset) async -> Range<Double>? {
        guard let (tracks, duration) = try? await asset.load(.tracks, .duration) else { return nil }
        var start = Double.infinity
        var soundEnd = 0.0
        for track in tracks where track.mediaType == .audio {
            forEachSample(of: track) { cursor in
                guard isStored(cursor, in: bytes) else { return }
                let time = cursor.presentationTimeStamp.seconds
                start = min(start, time)
                soundEnd = max(soundEnd, time + cursor.currentSampleDuration.seconds)
            }
        }
        var end: Double?
        var isBroken = false
        // In the order of decoding, in which a picture never depends on a later one.
        forEachSample(of: tracks.first { $0.mediaType == .video }) { cursor in
            let time = cursor.presentationTimeStamp.seconds
            if isStored(cursor, in: bytes) {
                isBroken = true
                end = nil
            } else if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue, time >= soundEnd {
                isBroken = false
                if start.isFinite, end == nil { end = time }
            }
            if isBroken { start = min(start, time) }
        }
        guard start < duration.seconds else { return nil }
        return start..<max(end ?? duration.seconds, start)
    }

    private static func isStored(_ cursor: AVSampleCursor, in bytes: Range<Int64>) -> Bool {
        let sample = cursor.currentSampleStorageRange
        return sample.offset < bytes.upperBound && sample.offset + sample.length > bytes.lowerBound
    }

    private static func forEachSample(of track: AVAssetTrack?, _ body: (AVSampleCursor) -> Void) {
        guard let cursor = track?.makeSampleCursorAtFirstSampleInDecodeOrder() else { return }
        repeat { body(cursor) } while cursor.stepInDecodeOrder(byCount: 1) == 1
    }

    /// Replaces the beginning of a file whose first chunk is damaged. The player needs it only to find the index of
    /// the video, so it is written anew: the type of the file and one box that fills the space up to the index.
    /// `nil` when the index is not at the end of the file, or is damaged too.
    static func newBeginning(for reader: any ContentReader, isQuickTime: Bool) async -> Data? {
        guard let layout = reader.entry.layout, let index = await indexOffset(in: reader, layout) else { return nil }
        let brand = Data((isQuickTime ? "qt  " : "mp42").utf8)
        var data = bigEndian(UInt32(20)) + Data("ftyp".utf8) + brand + bigEndian(UInt32(0)) + brand
        // The size 1 means that the real one follows in 64 bits.
        let size = UInt64(index) - UInt64(data.count)
        data += bigEndian(UInt32(1)) + Data("free".utf8) + bigEndian(size)
        return data
    }

    /// The index of a very long video has some megabytes.
    private static let maximumIndexSize = 64 << 20

    private static func indexOffset(in reader: any ContentReader, _ layout: ChunkLayout) async -> Int64? {
        var tail = Data()
        for chunk in (1..<max(layout.chunkCount, 1)).reversed() where tail.count < maximumIndexSize {
            let range = layout.plaintextRange(ofChunk: chunk)
            guard let data = try? await reader.read(range) else { return nil }
            // The name may lie across two chunks.
            let searched = data.count + 7
            tail = data + tail
            var end = min(searched, tail.count)
            while let name = tail.range(of: Data("moov".utf8), options: .backwards, in: 0..<end) {
                let start = name.lowerBound - 4
                if start >= 0, boxesFillData(tail, from: start) { return range.lowerBound + Int64(start) }
                end = name.upperBound - 1
            }
        }
        return nil
    }

    /// Whether whole boxes lie from `start` to the end. Otherwise the name was only a coincidence in other data.
    private static func boxesFillData(_ data: Data, from start: Int) -> Bool {
        var position = UInt64(start)
        let end = UInt64(data.count)
        while position + 8 <= end {
            var size = number(in: data, at: position, bytes: 4)
            if size == 1, position + 16 <= end { size = number(in: data, at: position + 8, bytes: 8) }
            guard size >= 8, size <= end - position else { return false }
            position += size
        }
        return position == end
    }

    private static func number(in data: Data, at position: UInt64, bytes: Int) -> UInt64 {
        data[Int(position)..<Int(position) + bytes].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func bigEndian(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
