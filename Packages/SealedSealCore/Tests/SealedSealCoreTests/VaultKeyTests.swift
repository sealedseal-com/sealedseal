import CryptoKit
import Foundation
import Testing

@testable import SealedSealCore

private func raw(_ key: SymmetricKey) -> Data {
    key.withUnsafeBytes { Data($0) }
}

@Test func vaultKeyIs32Bytes() {
    #expect(VaultKey().rawBytes.count == 32)
}

@Test func vaultKeyRejectsWrongLength() {
    #expect(throws: CoreError.invalidKeyLength) { try VaultKey(rawBytes: Data(count: 31)) }
    #expect(throws: CoreError.invalidKeyLength) { try VaultKey(rawBytes: Data(count: 33)) }
}

@Test func vaultKeyKeepsItsRawBytes() throws {
    let bytes = Data((0..<32).map { UInt8($0) })
    #expect(try VaultKey(rawBytes: bytes).rawBytes == bytes)
}

@Test func generatedKeysAndIDsAreUnique() {
    #expect(VaultKey().rawBytes != VaultKey().rawBytes)
    #expect(FileID() != FileID())
    #expect(FileID().bytes.count == 16)
}

@Test func subkeysAreDeterministicAndDistinct() throws {
    let vk = try VaultKey(rawBytes: Data(repeating: 7, count: 32))
    let f1 = try FileID(bytes: Data(repeating: 1, count: 16))
    let f2 = try FileID(bytes: Data(repeating: 2, count: 16))
    #expect(raw(vk.fileKey(for: f1)) == raw(vk.fileKey(for: f1)))
    let all = [
        raw(vk.catalogKey()), raw(vk.thumbnailKey()), raw(vk.fileKey(for: f1)), raw(vk.fileKey(for: f2)), vk.rawBytes,
    ]
    #expect(Set(all).count == 5)
    #expect(all.allSatisfy { $0.count == 32 })
}

/// Pins the derivation to the documented parameters: HKDF-SHA256, empty salt and the exact `info` strings.
@Test func subkeysUseTheDocumentedDerivation() throws {
    let bytes = Data(repeating: 7, count: 32)
    let id = Data((0..<16).map { UInt8($0) })
    let vk = try VaultKey(rawBytes: bytes)
    func derive(_ info: Data) -> Data {
        raw(
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: bytes), salt: Data(), info: info, outputByteCount: 32))
    }
    #expect(raw(vk.catalogKey()) == derive(Data("sealedseal/v1/catalog".utf8)))
    #expect(raw(vk.thumbnailKey()) == derive(Data("sealedseal/v1/thumbnail".utf8)))
    #expect(raw(vk.fileKey(for: try FileID(bytes: id))) == derive(Data("sealedseal/v1/file/".utf8) + id))
}

@Test func fileIDRejectsWrongLength() {
    #expect(throws: CoreError.invalidFileID) { try FileID(bytes: Data(count: 15)) }
}

@Test func fileIDCodingValidatesLength() throws {
    let id = FileID()
    #expect(try JSONDecoder().decode(FileID.self, from: JSONEncoder().encode(id)) == id)
    let short = try JSONEncoder().encode(["bytes": Data(count: 15)])
    #expect(throws: CoreError.invalidFileID) { try JSONDecoder().decode(FileID.self, from: short) }
}
