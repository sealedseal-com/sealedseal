import CryptoKit
import Foundation
import Testing

@testable import SealedSealCore

/// Weak parameters, only to keep the tests quick.
private func fast() -> KDFParameters {
    KDFParameters(salt: KDFParameters.standard().salt, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
}

private struct FailingHasher: PasswordHashing {
    func deriveKey(password: String, parameters: KDFParameters) throws -> SymmetricKey {
        throw CoreError.kdfFailed
    }
}

/// A copy of the header with some fields replaced, as if it had been damaged or written by another version.
private func altered(
    _ header: VaultHeader, version: UInt8? = nil, vaultID: UUID? = nil, kdf: KDFParameters? = nil,
    wrappedByPassword: Data? = nil, wrappedByRecovery: Data? = nil
) -> VaultHeader {
    VaultHeader(
        version: version ?? header.version, vaultID: vaultID ?? header.vaultID, kdf: kdf ?? header.kdf,
        wrappedByPassword: wrappedByPassword ?? header.wrappedByPassword,
        wrappedByRecovery: wrappedByRecovery ?? header.wrappedByRecovery)
}

@Test func createThenUnlockWithPassword() throws {
    let (h, vk, _) = try VaultHeader.create(password: "correct password", kdf: fast())
    #expect(try h.unlock(password: "correct password").rawBytes == vk.rawBytes)
}

@Test func wrongPasswordIsReported() throws {
    let (h, _, _) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(throws: CoreError.wrongPassword) { try h.unlock(password: "b") }
}

@Test func unlockWithRecoveryKey() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(try h.unlock(recoveryKey: rk).rawBytes == vk.rawBytes)
    #expect(try h.unlock(recoveryKey: RecoveryKey(rawBytes: rk.rawBytes)).rawBytes == vk.rawBytes)
    #expect(throws: CoreError.authenticationFailed) { try h.unlock(recoveryKey: RecoveryKey()) }
}

@Test func nfcAndNfdPasswordsUnlockTheSameVault() throws {
    let nfc = "p\u{159}\u{ED}li\u{161}"
    let nfd = nfc.decomposedStringWithCanonicalMapping
    #expect(Array(nfc.utf8) != Array(nfd.utf8))
    let (h, vk, _) = try VaultHeader.create(password: nfc, kdf: fast())
    #expect(try h.unlock(password: nfd).rawBytes == vk.rawBytes)
}

@Test func changingPasswordKeepsVaultKeyAndRecovery() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "old", kdf: fast())
    let h2 = try h.changingPassword(to: "new", vaultKey: vk, kdf: fast())
    #expect(try h2.unlock(password: "new").rawBytes == vk.rawBytes)
    #expect(throws: CoreError.wrongPassword) { try h2.unlock(password: "old") }
    #expect(try h2.unlock(recoveryKey: rk).rawBytes == vk.rawBytes)
    #expect(h2.vaultID == h.vaultID)
}

@Test func headerSurvivesJSONRoundTrip() throws {
    let (h, _, _) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(try JSONDecoder().decode(VaultHeader.self, from: JSONEncoder().encode(h)) == h)
}

@Test func corruptedHeaderIsNotWrongPassword() throws {
    let (h, _, _) = try VaultHeader.create(password: "a", kdf: fast())
    let salt = h.kdf.salt
    let damaged = [
        altered(h, wrappedByPassword: h.wrappedByPassword.dropLast()),
        altered(h, wrappedByPassword: h.wrappedByPassword + [0]),
        altered(h, wrappedByPassword: Data()),
        altered(h, kdf: KDFParameters(salt: salt.dropLast(), opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)),
        altered(h, kdf: KDFParameters(salt: salt, opsLimit: 0, memLimitBytes: 8 * 1024 * 1024)),
        altered(h, kdf: KDFParameters(salt: salt, opsLimit: 1, memLimitBytes: -1)),
    ]
    for header in damaged {
        #expect(throws: CoreError.corruptedHeader) { try header.unlock(password: "a") }
    }
}

@Test func futureHeaderVersionIsRejected() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "a", kdf: fast())
    // The version decides first: a newer format may have fields of other lengths.
    let future = altered(h, version: 2, wrappedByPassword: Data(count: 100), wrappedByRecovery: Data(count: 100))
    #expect(throws: CoreError.unsupportedVersion(2)) { try future.unlock(password: "a") }
    #expect(throws: CoreError.unsupportedVersion(2)) { try future.unlock(recoveryKey: rk) }
    #expect(throws: CoreError.unsupportedVersion(2)) {
        try future.changingPassword(to: "b", vaultKey: vk, kdf: fast())
    }
    #expect(throws: CoreError.unsupportedVersion(2)) { try future.replacingRecoveryKey(vaultKey: vk) }
    let json = Data(#"{"version":2,"somethingNew":true}"#.utf8)
    #expect(throws: CoreError.unsupportedVersion(2)) { try JSONDecoder().decode(VaultHeader.self, from: json) }
}

@Test func kdfFailureSurfacesAsError() throws {
    #expect(throws: CoreError.kdfFailed) {
        try VaultHeader.create(password: "a", hasher: FailingHasher(), kdf: fast())
    }
    let (h, vk, _) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(throws: CoreError.kdfFailed) { try h.unlock(password: "a", hasher: FailingHasher()) }
    #expect(throws: CoreError.kdfFailed) {
        try h.changingPassword(to: "b", vaultKey: vk, hasher: FailingHasher(), kdf: fast())
    }
}

@Test func twoVaultsWithSamePasswordDiffer() throws {
    let (h1, vk1, rk1) = try VaultHeader.create(password: "a", kdf: fast())
    let (h2, vk2, rk2) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(vk1.rawBytes != vk2.rawBytes)
    #expect(rk1 != rk2)
    #expect(h1.vaultID != h2.vaultID)
    #expect(h1.kdf.salt != h2.kdf.salt)
    #expect(h1.wrappedByPassword != h2.wrappedByPassword)
}

/// The real cost of an unlock: 3 passes over 64 MiB. The duration is in the test output.
@Test func standardParametersDeriveAKey() throws {
    let parameters = KDFParameters.standard()
    #expect(parameters.salt.count == 16)
    #expect(parameters.opsLimit == 3)
    #expect(parameters.memLimitBytes == 64 * 1024 * 1024)
    let key = try Argon2idHasher().deriveKey(password: "correct password", parameters: parameters)
    #expect(key.bitCount == 256)
}

/// The expected value comes from OpenSSL (`openssl kdf … ARGON2ID`), so it does not depend on Swift-Sodium.
@Test func argon2idMatchesAnIndependentImplementation() throws {
    let parameters = KDFParameters(
        salt: Data((0..<16).map { UInt8($0) }), opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
    let key = try Argon2idHasher().deriveKey(password: "p\u{159}\u{ED}li\u{161}", parameters: parameters)
    let hex = key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    #expect(hex == "c9c41a7f180a4a42f641aa165edcc15fa88e5833a50de406e7da4425225a51c5")
}

/// An impossible memory requirement makes the library itself fail, without allocating anything.
@Test func argon2idRefusalSurfacesAsKDFFailed() {
    let parameters = KDFParameters(salt: Data(count: 16), opsLimit: 1, memLimitBytes: .max)
    #expect(throws: CoreError.kdfFailed) {
        try Argon2idHasher().deriveKey(password: "a", parameters: parameters)
    }
}

/// Pins the wrapping to the documented layout and authenticated data.
@Test func wrapsUseTheDocumentedFormat() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(h.wrappedByPassword.count == 60)
    #expect(h.wrappedByRecovery.count == 60)
    let id = withUnsafeBytes(of: h.vaultID.uuid) { Data($0) }
    let passwordKey = try Argon2idHasher().deriveKey(password: "a", parameters: h.kdf)
    let byPassword = try AES.GCM.open(
        AES.GCM.SealedBox(combined: h.wrappedByPassword), using: passwordKey,
        authenticating: Data("sealedseal/v1/wrap/password".utf8) + id)
    let byRecovery = try AES.GCM.open(
        AES.GCM.SealedBox(combined: h.wrappedByRecovery), using: SymmetricKey(data: rk.rawBytes),
        authenticating: Data("sealedseal/v1/wrap/recovery".utf8) + id)
    #expect(byPassword == vk.rawBytes)
    #expect(byRecovery == vk.rawBytes)
}

@Test func wrapsAreBoundToTheVault() throws {
    let (h, _, rk) = try VaultHeader.create(password: "a", kdf: fast())
    let moved = altered(h, vaultID: UUID())
    #expect(throws: CoreError.wrongPassword) { try moved.unlock(password: "a") }
    #expect(throws: CoreError.authenticationFailed) { try moved.unlock(recoveryKey: rk) }
}

/// The recovery key is the way out when the password part is damaged, so it must not depend on it.
@Test func recoveryRepairsADamagedPasswordPart() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "a", kdf: fast())
    let damaged = altered(
        h, kdf: KDFParameters(salt: Data(), opsLimit: 0, memLimitBytes: 0), wrappedByPassword: Data())
    let recovered = try damaged.unlock(recoveryKey: rk)
    #expect(recovered.rawBytes == vk.rawBytes)
    let repaired = try damaged.changingPassword(to: "b", vaultKey: recovered, kdf: fast())
    #expect(try repaired.unlock(password: "b").rawBytes == vk.rawBytes)
}

@Test func passwordOpensAHeaderWithADamagedRecoveryPart() throws {
    let (h, vk, rk) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(!h.isRecoveryPartDamaged)
    for part in [h.wrappedByRecovery.dropLast(), h.wrappedByRecovery + [0], Data()] {
        let damaged = altered(h, wrappedByRecovery: part)
        #expect(damaged.isRecoveryPartDamaged)
        #expect(try damaged.unlock(password: "a").rawBytes == vk.rawBytes)
        #expect(throws: CoreError.wrongPassword) { try damaged.unlock(password: "b") }
        #expect(throws: CoreError.corruptedHeader) { try damaged.unlock(recoveryKey: rk) }
        // The password can still be changed; the damage stays visible.
        let changed = try damaged.changingPassword(to: "b", vaultKey: vk, kdf: fast())
        #expect(try changed.unlock(password: "b").rawBytes == vk.rawBytes)
        #expect(changed.isRecoveryPartDamaged)
    }
}

@Test func replacingRecoveryKeyKeepsEverythingElse() throws {
    let (h, vk, oldKey) = try VaultHeader.create(password: "a", kdf: fast())
    let (h2, newKey) = try h.replacingRecoveryKey(vaultKey: vk)
    #expect(newKey != oldKey)
    #expect(try h2.unlock(recoveryKey: newKey).rawBytes == vk.rawBytes)
    #expect(throws: CoreError.authenticationFailed) { try h2.unlock(recoveryKey: oldKey) }
    #expect(try h2.unlock(password: "a").rawBytes == vk.rawBytes)
    #expect(altered(h2, wrappedByRecovery: h.wrappedByRecovery) == h)
}

@Test func replacingRecoveryKeyRepairsADamagedRecoveryPart() throws {
    let (h, _, _) = try VaultHeader.create(password: "a", kdf: fast())
    let damaged = altered(h, wrappedByRecovery: h.wrappedByRecovery.dropLast())
    let vk = try damaged.unlock(password: "a")
    let (repaired, newKey) = try damaged.replacingRecoveryKey(vaultKey: vk)
    #expect(!repaired.isRecoveryPartDamaged)
    #expect(try repaired.unlock(recoveryKey: newKey).rawBytes == vk.rawBytes)
}

@Test func invalidParametersAreRefusedWhenWrapping() throws {
    let short = KDFParameters(salt: Data(count: 15), opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
    #expect(throws: CoreError.malformed) { try VaultHeader.create(password: "a", kdf: short) }
    let (h, vk, _) = try VaultHeader.create(password: "a", kdf: fast())
    #expect(throws: CoreError.malformed) { try h.changingPassword(to: "b", vaultKey: vk, kdf: short) }
}

@Test func recoveryKeyRejectsWrongLength() {
    #expect(RecoveryKey().rawBytes.count == 32)
    #expect(throws: CoreError.invalidKeyLength) { try RecoveryKey(rawBytes: Data(count: 31)) }
    #expect(throws: CoreError.invalidKeyLength) { try RecoveryKey(rawBytes: Data(count: 33)) }
}

/// Returns a constant key at once, so that expensive parameters can be tested without the derivation.
private struct InstantHasher: PasswordHashing {
    func deriveKey(password: String, parameters: KDFParameters) throws -> SymmetricKey {
        SymmetricKey(data: Data(count: 32))
    }
}

@Test(arguments: [(20, 1 << 30), (1, 8192)])
func kdfLimitsAtTheBoundsAreAccepted(opsLimit: Int, memLimitBytes: Int) throws {
    let kdf = KDFParameters(salt: Data(count: 16), opsLimit: opsLimit, memLimitBytes: memLimitBytes)
    let (h, vk, _) = try VaultHeader.create(password: "a", hasher: InstantHasher(), kdf: kdf)
    #expect(try h.unlock(password: "a", hasher: InstantHasher()).rawBytes == vk.rawBytes)
}

/// The working hasher proves that the header is refused before the derivation, not by it.
@Test(arguments: [(21, 1 << 30), (20, (1 << 30) + 1), (0, 8192), (-1, 8192), (1, 8191), (1, 0), (1, -1)])
func kdfLimitsOutsideTheBoundsAreRefused(opsLimit: Int, memLimitBytes: Int) throws {
    let (h, vk, _) = try VaultHeader.create(password: "a", hasher: InstantHasher(), kdf: fast())
    let kdf = KDFParameters(salt: h.kdf.salt, opsLimit: opsLimit, memLimitBytes: memLimitBytes)
    #expect(throws: CoreError.corruptedHeader) {
        try altered(h, kdf: kdf).unlock(password: "a", hasher: InstantHasher())
    }
    // A header that could not be opened again must not be created either.
    #expect(throws: CoreError.malformed) {
        try h.changingPassword(to: "b", vaultKey: vk, hasher: InstantHasher(), kdf: kdf)
    }
}
