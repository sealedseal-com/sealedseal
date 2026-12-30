import CloudKit
import SealedSealStorage
import SealedSealSync

/// Converts between sealed records and those of CloudKit. The types and fields are part of the schema in iCloud, which
/// cannot be taken back once it is in production.
enum CloudKitRecords {
    /// The record with the random identifier of its zone.
    static let zoneName = "zone"
    static let vaultName = "vault"

    static var entryType: String { RecordType.entry }

    private enum RecordType {
        static let zone = "Zone"
        static let vault = "Vault"
        static let entry = "Entry"
        static let thumbnail = "Thumbnail"
        static let chunk = "Chunk"
    }

    private enum Field {
        static let id = "id"
        static let header = "header"
        static let sealed = "sealed"
        static let content = "content"
        static let data = "data"
    }

    static func zoneID(_ zone: CloudZone) -> CKRecordZone.ID { CKRecordZone.ID(zoneName: zone.rawValue) }

    static func recordID(_ name: String, in zone: CloudZone) -> CKRecord.ID {
        CKRecord.ID(recordName: name, zoneID: zoneID(zone))
    }

    // MARK: Entries, the header and thumbnails

    /// Refuses names that repeat, chunks, and system fields of another record.
    static func records(_ records: [CloudRecord], in zone: CloudZone) throws -> [CKRecord] {
        guard Set(records.map(\.name)).count == records.count else { throw CloudError(.invalidArguments) }
        return try records.map { try self.record($0, in: zone) }
    }

    private static func record(_ record: CloudRecord, in zone: CloudZone) throws -> CKRecord {
        guard zone != .chunks, record.name != zoneName else { throw CloudError(.invalidArguments) }
        let type =
            if zone == .thumbnails { RecordType.thumbnail } else {
                record.name == vaultName ? RecordType.vault : RecordType.entry
            }
        let id = recordID(record.name, in: zone)
        let result: CKRecord
        if let systemFields = record.systemFields {
            guard let known = decoded(systemFields), known.recordID == id, known.recordType == type else {
                throw CloudError(.invalidArguments)
            }
            result = known
        } else {
            result = CKRecord(recordType: type, recordID: id)
        }
        result[type == RecordType.vault ? Field.header : Field.sealed] = record.sealed
        if type == RecordType.entry, let content = record.content { result[Field.content] = content }
        return result
    }

    /// Throws for a record this version does not know, so that it is never skipped in silence.
    static func cloudRecord(_ record: CKRecord) throws -> CloudRecord {
        let field =
            switch record.recordType {
            case RecordType.vault: Field.header
            case RecordType.entry, RecordType.thumbnail: Field.sealed
            default: throw CloudError(.incompatibleVersion)
            }
        guard let sealed = record[field] as? Data else { throw CloudError(.incompatibleVersion) }
        return CloudRecord(
            name: record.recordID.recordName, sealed: sealed, content: record[Field.content] as? Int,
            systemFields: systemFields(of: record))
    }

    // MARK: Chunks

    static func chunk(_ file: URL, name: String) -> CKRecord {
        let record = CKRecord(recordType: RecordType.chunk, recordID: recordID(name, in: .chunks))
        record[Field.data] = CKAsset(fileURL: file)
        return record
    }

    /// The file is in a staging area of the system, which deletes it at any time.
    static func chunkFile(in record: CKRecord) throws -> URL {
        guard let file = (record[Field.data] as? CKAsset)?.fileURL else { throw CloudError(.assetNotAvailable) }
        return file
    }

    // MARK: Zones

    static func zoneRecord(for zone: CloudZone) -> CKRecord {
        let record = CKRecord(recordType: RecordType.zone, recordID: recordID(zoneName, in: zone))
        record[Field.id] = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        return record
    }

    static func zoneIdentifier(in record: CKRecord) throws -> Data {
        guard let id = record[Field.id] as? Data else { throw CloudError(.incompatibleVersion) }
        return id
    }

    // MARK: System fields and tokens

    static func systemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    /// The record without its fields.
    private static func decoded(_ systemFields: Data) -> CKRecord? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) else { return nil }
        unarchiver.requiresSecureCoding = true
        defer { unarchiver.finishDecoding() }
        return CKRecord(coder: unarchiver)
    }

    static func data(_ token: CKServerChangeToken) throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    /// An unreadable token is as good as an expired one: the zone is fetched from the beginning.
    static func token(_ data: Data) throws -> CKServerChangeToken {
        guard let token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
        else { throw CloudError.tokenExpired }
        return token
    }
}
