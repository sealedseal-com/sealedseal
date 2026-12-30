import CloudKit
import Foundation
import SealedSealStorage
import SealedSealSync
import Testing

@testable import SealedSealCloudKit

/// Compares `Config/CloudKitSchema.ckdb` with the records the app really makes. What is missing there cannot be saved in
/// production, and what is superfluous can never be removed.
struct SchemaFileTests {
    private struct WrongSyntax: Error { let text: String }

    private struct RecordTypeInFile {
        /// Name and type of each field, with its options.
        var fields: [String: String] = [:]
        var grants: Set<String> = []
    }

    /// The type every container has, as in Apple's empty schema (`empty.ckdb` in `apple/sample-cloudkit-tooling`).
    private static let users = """
            RECORD TYPE Users (
                "___createTime" TIMESTAMP,
                "___createdBy" REFERENCE,
                "___etag" STRING,
                "___modTime" TIMESTAMP,
                "___modifiedBy" REFERENCE,
                "___recordID" REFERENCE,
                roles LIST<INT64>,
                GRANT WRITE TO "_creator",
                GRANT READ TO "_world"
            );

        """

    /// The file without the type of CloudKit, which must be there unchanged.
    private static func file() throws -> String {
        var folder = URL(filePath: #filePath)
        for _ in 0..<5 { folder.deleteLastPathComponent() }
        let text = try String(contentsOf: folder.appending(path: "Config/CloudKitSchema.ckdb"), encoding: .utf8)
        let parts = text.components(separatedBy: users)
        try #require(parts.count == 2)
        return parts.joined()
    }

    /// Only the part of the language the file uses; anything else is an error.
    private static func parse(_ text: String) throws -> [String: RecordTypeInFile] {
        let code = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }.joined(separator: " ")
        guard let schema = code.wholeMatch(of: /DEFINE SCHEMA (.*);/) else { throw WrongSyntax(text: code) }
        var types: [String: RecordTypeInFile] = [:]
        for statement in schema.1.split(separator: ";") {
            guard let type = statement.wholeMatch(of: /\s*RECORD TYPE ([A-Za-z][A-Za-z0-9_]*) \((.*)\)\s*/) else {
                throw WrongSyntax(text: String(statement))
            }
            var result = RecordTypeInFile()
            for line in type.2.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if line.hasPrefix("GRANT ") {
                    #expect(result.grants.insert(line).inserted)
                } else if let field = line.wholeMatch(of: /([A-Za-z][A-Za-z0-9_]*) +([A-Z0-9 ]+)/) {
                    #expect(result.fields.updateValue(String(field.2), forKey: String(field.1)) == nil)
                } else {
                    throw WrongSyntax(text: line)
                }
            }
            #expect(types.updateValue(result, forKey: String(type.1)) == nil)
        }
        return types
    }

    /// A record as the app saves it, with all fields the type can have.
    private static func record(_ type: CloudKitRecords.RecordType) throws -> CKRecord {
        let sealed = Data([1, 2, 3])
        let (record, zone): (CloudRecord, CloudZone)
        switch type {
        case .zone: return CloudKitRecords.zoneRecord(for: .catalog)
        case .chunk: return CloudKitRecords.chunk(URL(filePath: "/dev/null"), name: "0a-0")
        case .vault: (record, zone) = (CloudRecord(name: CloudKitRecords.vaultName, sealed: sealed), .catalog)
        case .entry: (record, zone) = (CloudRecord(name: "0a", sealed: sealed, content: 2), .catalog)
        case .thumbnail: (record, zone) = (CloudRecord(name: "0a", sealed: sealed), .thumbnails)
        }
        return try #require(try CloudKitRecords.records([record], in: zone).first)
    }

    /// The name of the type in the schema language.
    private static func typeName(of value: any CKRecordValue) throws -> String {
        switch value {
        case is Data: "BYTES"
        case is CKAsset: "ASSET"
        case let number as NSNumber where !CFNumberIsFloatType(number): "INT64"
        default: throw WrongSyntax(text: "\(type(of: value))")
        }
    }

    @Test func fileMatchesRecordsOfApp() throws {
        var expected: [String: [String: String]] = [:]
        for type in CloudKitRecords.RecordType.allCases {
            let record = try Self.record(type)
            #expect(record.recordType == type.rawValue)
            // Such a field has another type in the schema, which cannot be changed later.
            #expect(record.encryptedValues.allKeys().isEmpty)
            expected[record.recordType] = try record.allKeys().reduce(into: [:]) { fields, key in
                fields[key] = try Self.typeName(of: try #require(record[key] as (any CKRecordValue)?))
            }
        }
        // No field of the app was left out of the records above.
        let used = Set(expected.values.flatMap(\.keys))
        #expect(used == Set(CloudKitRecords.Field.allCases.map(\.rawValue)))
        #expect(try Self.parse(Self.file()).mapValues(\.fields) == expected)
    }

    /// Those CloudKit gives to a new type. They apply only to the public database, which the app does not use.
    @Test func fileHasDefaultGrants() throws {
        let types = try Self.parse(Self.file())
        #expect(!types.isEmpty)
        for type in types.values {
            #expect(
                type.grants == [
                    "GRANT WRITE TO \"_creator\"", "GRANT CREATE TO \"_icloud\"", "GRANT READ TO \"_world\"",
                ])
        }
    }

    @Test func differencesAreFound() throws {
        let file = try Self.file()
        let original = try Self.parse(file).mapValues(\.fields)
        for (old, new) in [
            ("content INT64", "content STRING"), ("header BYTES", "header ENCRYPTED BYTES"),
            ("header BYTES", "header BYTES QUERYABLE"), ("id BYTES,", ""), ("data ASSET", "date ASSET"),
        ] {
            #expect(file.contains(old))
            #expect(try Self.parse(file.replacingOccurrences(of: old, with: new)).mapValues(\.fields) != original)
        }
    }
}
