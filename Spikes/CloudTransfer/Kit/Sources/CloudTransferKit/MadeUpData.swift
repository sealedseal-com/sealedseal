import Foundation

/// Random-looking data that cannot be compressed, like encrypted data. It is not encryption.
///
/// The same seed and stream always give the same bytes, so any device can tell what it should have received
/// and no source file of several gigabytes is needed.
public enum MadeUpData {
    public static func bytes(count: Int, seed: UInt64, stream: UInt64) -> Data {
        // The stream number is mixed first; plain addition would make streams shifted copies of each other.
        var state = mix(seed ^ mix(stream &+ step))
        let wordCount = (count + 7) / 8
        let words = [UInt64](unsafeUninitializedCapacity: wordCount) { buffer, initialized in
            for index in 0..<wordCount {
                state &+= step
                buffer.initializeElement(at: index, to: mix(state).littleEndian)
            }
            initialized = wordCount
        }
        return words.withUnsafeBytes { Data($0.prefix(count)) }
    }

    // SplitMix64.
    private static let step: UInt64 = 0x9E37_79B9_7F4A_7C15

    private static func mix(_ value: UInt64) -> UInt64 {
        var word = value
        word = (word ^ (word >> 30)) &* 0xBF58_476D_1CE4_E5B9
        word = (word ^ (word >> 27)) &* 0x94D0_49BB_1331_11EB
        return word ^ (word >> 31)
    }
}
