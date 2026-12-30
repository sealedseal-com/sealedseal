import CryptoKit
import Foundation

/// The recovery key in the form the user writes down and types back.
///
/// The form is not decided yet (specification, section 10). This is the only place that knows it.
/// Now: 14 groups of 4 characters. The 280 bits are the 32 bytes of the key followed by the first 3 bytes of their
/// SHA-256, which reveal a typing mistake. The alphabet has no I, L, O and U; reading accepts them as 1, 1 and 0.
///
/// It must never be stored or logged; its description hides the key. Only `RecoveryKeyClipboard` may put it on the
/// clipboard, when the user asks for a copy of a newly created key.
public struct RecoveryKeyCode: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public enum ParsingError: Error, Equatable, Sendable {
        case incomplete, tooLong, invalidCharacter, mistyped
    }

    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let keyLength = 32
    private static let checksumLength = 3
    private static let characterCount = 56
    private static let groupLength = 4

    public let rawBytes: Data

    /// Returns `nil` unless there are exactly 32 bytes.
    public init?(rawBytes: Data) {
        guard rawBytes.count == Self.keyLength else { return nil }
        self.rawBytes = Data(rawBytes)
    }

    /// Reads a typed key. Case, white space and dashes do not matter.
    public init(parsing text: String) throws(ParsingError) {
        var values: [UInt8] = []
        for character in text where !character.isWhitespace && !Self.isDash(character) {
            guard let value = Self.value(of: character) else { throw .invalidCharacter }
            values.append(value)
        }
        guard values.count >= Self.characterCount else { throw .incomplete }
        guard values.count == Self.characterCount else { throw .tooLong }

        let bytes = Self.regroup(values, from: 5, to: 8)
        let key = Data(bytes.prefix(Self.keyLength))
        guard Array(bytes.dropFirst(Self.keyLength)) == Self.checksum(of: key) else { throw .mistyped }
        rawBytes = key
    }

    /// An unfinished or wrong key as typed, in the same groups as the shown key, for comparing with the paper.
    static func grouped(_ typed: String) -> String {
        let characters = Array(typed.uppercased().filter { !$0.isWhitespace && !isDash($0) })
        return stride(from: 0, to: characters.count, by: groupLength)
            .map { String(characters[$0..<min($0 + groupLength, characters.count)]) }
            .joined(separator: " ")
    }

    /// The groups to show, in reading order.
    public var groups: [String] {
        let characters = Self.regroup(Array(rawBytes) + Self.checksum(of: rawBytes), from: 8, to: 5)
            .map { Self.alphabet[Int($0)] }
        return stride(from: 0, to: characters.count, by: Self.groupLength)
            .map { String(characters[$0..<$0 + Self.groupLength]) }
    }

    /// The whole key as one text, with groups joined by dashes.
    public var text: String { groups.joined(separator: "-") }

    public var description: String { "RecoveryKeyCode(hidden)" }
    public var customMirror: Mirror { Mirror(self, children: []) }

    private static func checksum(of key: Data) -> [UInt8] {
        Array(SHA256.hash(data: key).prefix(checksumLength))
    }

    private static func isDash(_ character: Character) -> Bool {
        ["-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}"].contains(character)
    }

    private static func value(of character: Character) -> UInt8? {
        switch character {
        case "o", "O": 0
        case "i", "I", "l", "L": 1
        default:
            character.isASCII
                ? alphabet.firstIndex(of: Character(character.uppercased())).map(UInt8.init) : nil
        }
    }

    /// Reads the values as one stream of bits, most significant first, and cuts it into values of another width.
    private static func regroup(_ values: [UInt8], from inputBits: Int, to outputBits: Int) -> [UInt8] {
        var result: [UInt8] = []
        var buffer: UInt32 = 0
        var bufferedBits = 0
        for value in values {
            buffer = buffer << inputBits | UInt32(value)
            bufferedBits += inputBits
            while bufferedBits >= outputBits {
                bufferedBits -= outputBits
                result.append(UInt8(buffer >> bufferedBits & (1 << outputBits - 1)))
            }
            buffer &= 1 << bufferedBits - 1
        }
        return result
    }
}
