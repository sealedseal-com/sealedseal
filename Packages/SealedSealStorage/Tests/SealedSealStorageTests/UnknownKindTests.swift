import CryptoKit
import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct UnknownKindTests {
    private let vault: TestVault
    private let cloud = StubCloud()
    private let mac: Device
    private let phone: Device

    init() async throws {
        vault = try TestVault()
        await (try vault.create()).close()
        mac = try Device(vault, root: vault.root)
        phone = try Device(vault, root: vault.root.deletingLastPathComponent().appending(path: "Second"))
    }

    /// What a version of the app does with a kind added after it. The version that knows it reads the record later.
    @Test func entryOfUnknownKindStaysSealed() async throws {
        let source = try vault.makeSource("a.zip", length: 100)
        let file = try await mac.store.importFile(at: source)
        try await cloud.sync(mac)
        let name = try #require(try await mac.store.catalog()[file.id]).recordName
        var known = Data()
        let record = try await cloud.replace {
            known = $0
            return try self.withUnknownKind($0, recordName: name)
        }
        for _ in 0..<2 {
            try await cloud.fetch(phone, fromStart: true)
            #expect(try await phone.store.applyInbox().isEmpty)
            #expect(await phone.store.unreadableEntryCount == 1)
        }
        #expect(try await phone.store.children(of: nil).isEmpty)
        #expect(try phone.rows("SELECT sealed FROM inbox") == [[.blob(record)]])
        #expect(try await phone.sync.nextEntries(limit: 10, maxBytes: 100_000).isEmpty)

        _ = try await cloud.replace { _ in known }
        try await cloud.fetch(phone)
        #expect(try await phone.store.applyInbox().added == [file.id])
        #expect(await phone.store.unreadableEntryCount == 0)
        #expect(try await phone.store.item(file.id).kind == .other)
    }

    private func withUnknownKind(_ sealed: Data, recordName: String) throws -> Data {
        let key = vault.vaultKey.catalogKey()
        let context = Data("sealedseal/v1/catalog/\(recordName)".utf8)
        let box = try AES.GCM.SealedBox(combined: sealed.dropFirst())
        let json = try #require(String(bytes: AES.GCM.open(box, using: key, authenticating: context), encoding: .utf8))
        let changed = json.replacing(#""kind":"other""#, with: #""kind":"future""#)
        try #require(changed != json)
        return Data([1])
            + (try #require(AES.GCM.seal(Data(changed.utf8), using: key, authenticating: context).combined))
    }
}
