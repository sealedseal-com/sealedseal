import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

/// A made-up vault with its key and a shared container, removed when the instance goes away.
final class TestPlace: Sendable {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "SealedSealShareTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let header: VaultHeader
    let vaultKey: VaultKey
    var container: URL { directory.appending(path: "Group/Handoff", directoryHint: .isDirectory) }

    init(isBiometricsOn: Bool? = true) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Weak parameters, only to keep the tests quick.
        let kdf = KDFParameters(salt: KDFParameters.standard().salt, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
        let vault = try VaultHeader.create(password: "password", kdf: kdf)
        (header, vaultKey) = (vault.header, vault.vaultKey)
        if let isBiometricsOn {
            try HandoffDescriptor(vaultID: header.vaultID, isBiometricsOn: isBiometricsOn).write(to: container)
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func makeSource(_ name: String, _ text: String = "made up") throws -> URL {
        let url = directory.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func count(in part: String) -> Int {
        let folder = container.appending(path: "\(header.vaultID.uuidString.lowercased())/\(part)")
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0
    }

    /// What the app finds in the vault after it takes the files over.
    func takeOver() async throws -> [String] {
        let store = try VaultStore.create(
            at: directory.appending(path: "Vault"), header: header, vaultKey: vaultKey,
            configuration: StorageConfiguration(cacheLimitBytes: 1_000_000, keepEverythingLocal: true))
        let report = try await store.takeOverHandoff(from: container)
        await store.close()
        return report.added.map(\.name).sorted()
    }
}

/// Something that happens once and that others wait for.
final class Gate: Sendable {
    private let stream = AsyncStream.makeStream(of: Void.self)

    func open() { stream.continuation.finish() }
    func wait() async { for await _ in stream.stream {} }
}

/// A value shared with other tasks. Swift of Xcode 26 does not let a task capture a `Mutex` itself.
final class Box<Value: Sendable>: Sendable {
    private let content: Mutex<Value>

    init(_ value: Value) { content = Mutex(value) }

    var value: Value {
        get { content.withLock { $0 } }
        set { content.withLock { $0 = newValue } }
    }
    func change(_ body: @Sendable (inout Value) -> Void) { content.withLock { body(&$0) } }
}
