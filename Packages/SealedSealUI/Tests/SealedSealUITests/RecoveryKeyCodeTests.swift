import Foundation
import Testing

@testable import SealedSealUI

@Suite struct RecoveryKeyCodeTests {
    private let zeros = RecoveryKeyCode(rawBytes: Data(count: 32))

    @Test func hasFourteenGroupsOfFour() throws {
        let code = try #require(zeros)
        #expect(code.groups.count == 14)
        #expect(code.groups.allSatisfy { $0.count == 4 })
        #expect(code.text.count == 14 * 4 + 13)
    }

    /// SHA-256 of 32 zero bytes starts with 66 68 7A. The 256 zero bits end inside the 52nd character.
    @Test func matchesKnownText() throws {
        #expect(try #require(zeros).text == String(repeating: "0000-", count: 12) + "0006-CT3T")
    }

    @Test func roundTrips() throws {
        for _ in 0..<200 {
            let bytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            let code = try #require(RecoveryKeyCode(rawBytes: bytes))
            #expect(try RecoveryKeyCode(parsing: code.text).rawBytes == bytes)
        }
    }

    @Test func acceptsLooseTyping() throws {
        let code = try #require(RecoveryKeyCode(rawBytes: Data(0..<32)))
        let typed = code.groups.joined(separator: " \n").lowercased()
            .replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l")
        #expect(try RecoveryKeyCode(parsing: typed) == code)
        #expect(try RecoveryKeyCode(parsing: code.groups.joined(separator: "\u{2013}")) == code)
    }

    @Test func everyChangedCharacterIsFound() throws {
        let text = try #require(RecoveryKeyCode(rawBytes: Data(0..<32))).groups.joined()
        for index in text.indices {
            var changed = text
            changed.replaceSubrange(index...index, with: text[index] == "7" ? "8" : "7")
            #expect(throws: RecoveryKeyCode.ParsingError.mistyped) { try RecoveryKeyCode(parsing: changed) }
        }
    }

    @Test func wrongInputIsNamed() throws {
        let text = try #require(zeros).text
        #expect(throws: RecoveryKeyCode.ParsingError.incomplete) { try RecoveryKeyCode(parsing: "") }
        #expect(throws: RecoveryKeyCode.ParsingError.incomplete) {
            try RecoveryKeyCode(parsing: String(text.dropLast()))
        }
        #expect(throws: RecoveryKeyCode.ParsingError.tooLong) { try RecoveryKeyCode(parsing: text + "0") }
        #expect(throws: RecoveryKeyCode.ParsingError.invalidCharacter) { try RecoveryKeyCode(parsing: "U" + text) }
        #expect(RecoveryKeyCode(rawBytes: Data(count: 31)) == nil)
    }

    @Test func typedTextIsGrouped() {
        #expect(RecoveryKeyCode.grouped("") == "")
        #expect(RecoveryKeyCode.grouped("ab-cd 12\u{2013}u") == "ABCD 12U")
        #expect(RecoveryKeyCode.grouped("abcd1234") == "ABCD 1234")
    }

    @Test func descriptionHidesKey() throws {
        let code = try #require(zeros)
        var dumped = ""
        dump(code, to: &dumped)
        for text in ["\(code)", String(reflecting: code), dumped] {
            #expect(!text.contains("0000"))
            #expect(!text.contains("32 bytes"))
        }
    }
}
