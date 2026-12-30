import Foundation
import SealedSealStorage
import SealedSealSync

/// The data of one iCloud account.
struct FakeAccount {
    var zones: [CloudZone: FakeZone] = [:]
    var removedByUser: Set<CloudZone> = []
    var quota: Int?

    var usedBytes: Int {
        zones.values.reduce(0) { sum, zone in zone.records.values.reduce(sum) { $0 + $1.sealed.count } }
    }

    func existingZone(_ zone: CloudZone) throws -> FakeZone {
        if let existing = zones[zone] { return existing }
        throw removedByUser.contains(zone) ? CloudError.zoneDeletedByUser : CloudError.zoneMissing
    }

    /// Returns the new system fields by name. What does not need more space passes also when the storage is full.
    mutating func store(
        _ records: [CloudRecord], in zone: CloudZone, version: inout Int
    ) throws -> [String: Data] {
        var changed = try existingZone(zone)
        let growth = records.reduce(0) { $0 + $1.sealed.count - (changed.records[$1.name]?.sealed.count ?? 0) }
        if let quota, growth > 0, usedBytes + growth > quota { throw CloudError.storageFull }

        var fields: [String: Data] = [:]
        for record in records {
            version += 1
            let stored = FakeZone.Stored(sealed: record.sealed, content: record.content, version: version)
            changed.records[record.name] = stored
            changed.deleted[record.name] = nil
            fields[record.name] = stored.systemFields(named: record.name)
        }
        zones[zone] = changed
        return fields
    }
}

struct FakeZone {
    struct Stored {
        let sealed: Data
        let content: Int?
        /// Works as the change tag and as the position among the changes.
        let version: Int

        func systemFields(named name: String) -> Data { encoded(SystemFields(name: name, version: version)) }

        func record(named name: String) -> CloudRecord {
            CloudRecord(name: name, sealed: sealed, content: content, systemFields: systemFields(named: name))
        }
    }

    private struct SystemFields: Codable {
        let name: String
        let version: Int
    }

    private struct Token: Codable {
        let zoneID: Data
        let generation: Int
        /// Everything up to this version has been fetched.
        let version: Int
        /// The version at the start of the fetch from the beginning. Older deletions are not reported.
        let start: Int
    }

    let id = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
    var records: [String: Stored] = [:]
    /// Versions of deletions by the name of the record.
    var deleted: [String: Int] = [:]

    func reasonToRefuse(_ record: CloudRecord) -> CloudError? {
        let current = records[record.name]
        guard let systemFields = record.systemFields else {
            return current.map { .conflict($0.record(named: record.name)) }
        }
        guard let known = try? JSONDecoder().decode(SystemFields.self, from: systemFields), known.name == record.name
        else { return .invalidArguments }
        guard let current else { return .notFound }
        return current.version == known.version ? nil : .conflict(current.record(named: record.name))
    }

    /// `version` is the current one of the cloud.
    func changes(since data: Data?, limit: Int, version: Int, generation: Int) throws -> CloudPage {
        var token = Token(zoneID: id, generation: generation, version: 0, start: version)
        if let data {
            guard let known = try? JSONDecoder().decode(Token.self, from: data), known.zoneID == id,
                known.generation == generation
            else { throw CloudError.tokenExpired }
            token = known
        }
        let deletedAfter = max(token.version, token.start)
        let changes =
            (records.lazy.map { (name: $0, version: $1.version) }.filter { $0.version > token.version }
            + deleted.lazy.map { (name: $0, version: $1) }.filter { $0.version > deletedAfter })
            .sorted { $0.version < $1.version }

        let page = changes.prefix(limit)
        let next = Token(
            zoneID: id, generation: generation, version: page.last?.version ?? token.version, start: token.start)
        return CloudPage(
            records: page.compactMap { change in records[change.name]?.record(named: change.name) },
            deletedNames: page.map(\.name).filter { records[$0] == nil },
            token: encoded(next),
            hasMore: changes.count > page.count)
    }
}

private func encoded(_ value: some Encodable) -> Data {
    // Encoding numbers, strings and data to JSON cannot fail.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try! encoder.encode(value)  // swiftlint:disable:this force_try
}
