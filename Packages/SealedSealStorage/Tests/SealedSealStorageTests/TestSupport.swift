import Foundation

@testable import SealedSealStorage

struct TestError: Error {}

/// A new directory in the temporary directory, removed when the instance goes away.
final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "SealedSealStorageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    var databaseURL: URL { url.appending(path: "catalog.sqlite") }
}

extension Database {
    /// The first column of the first row.
    func value(_ sql: String, _ values: [SQLValue] = []) throws -> SQLValue? {
        try rows(sql, values).first?.first
    }
}
