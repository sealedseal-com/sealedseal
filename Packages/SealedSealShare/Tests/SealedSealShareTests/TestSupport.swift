import Foundation
import SealedSealCore
import SealedSealKeychain
import SealedSealStorage
import Synchronization

@testable import SealedSealShare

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

/// Delivers a file from the disk, if asked only after `gate` opens.
struct FakeItem: SharedItem {
    let url: URL
    var isSupported = true
    var gate: Gate?
    var parts: [Double?] = []
    /// When the other app calls it otherwise than the delivered file.
    var suggestedName: String?
    var fileExtension: String?
    var name: String? { suggestedName ?? url.lastPathComponent }

    func withFile(
        progress: @escaping @Sendable (Double?) -> Void, _ body: @escaping @Sendable (URL) async throws -> Void
    ) async throws {
        for part in parts { progress(part) }
        await gate?.wait()
        try Task.checkCancellation()
        try await body(url)
    }
}

/// Answers with the key or an error. With `isHeld` only after it is cancelled or `answer` is called.
final class FakePrompt: BiometricKeyRequest {
    private let result: Result<VaultKey, KeyStoreError>
    private let gate = Gate()
    private let isHeld: Bool
    let count = Mutex(0)
    let cancelCount = Mutex(0)

    init(_ result: Result<VaultKey, KeyStoreError>, isHeld: Bool = false) {
        self.result = result
        self.isHeld = isHeld
    }

    func key() async throws -> VaultKey {
        count.withLock { $0 += 1 }
        if isHeld { await gate.wait() }
        return try result.get()
    }

    func answer() { gate.open() }

    func cancel() {
        cancelCount.withLock { $0 += 1 }
        gate.open()
    }
}

final class FakeCapture: CaptureSource {
    private var onChange: (@MainActor @Sendable () -> Void)?
    var isCaptured = false { didSet { onChange?() } }
    func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) { self.onChange = onChange }
}

final class FakeActivity: ExpiringActivity {
    private let expiration = Mutex<(@Sendable () -> Void)?>(nil)
    let isRunning = Mutex(false)

    func begin(onExpiration: @escaping @Sendable () -> Void) {
        expiration.withLock { $0 = onExpiration }
        isRunning.withLock { $0 = true }
    }

    func end() { isRunning.withLock { $0 = false } }
    func expire() { expiration.withLock { $0 }?() }
}
