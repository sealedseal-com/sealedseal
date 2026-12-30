import Foundation

/// What the app tells the share extension about its vault, in `vault.json` of the shared container. Nothing in it is
/// secret: the identifier is also the name of a directory there.
public struct HandoffDescriptor: Codable, Sendable, Equatable {
    /// The only version of the layout of the container so far.
    private static let currentVersion = 1

    private let version: Int
    public let vaultID: UUID
    /// Whether the app can be unlocked with biometrics, so whether there is a key to ask for.
    public let isBiometricsOn: Bool

    public init(vaultID: UUID, isBiometricsOn: Bool) {
        version = Self.currentVersion
        self.vaultID = vaultID
        self.isBiometricsOn = isBiometricsOn
    }

    /// The container for `HandoffWriter` and `VaultStore.takeOverHandoff` in an App Group. `nil` when this build does not
    /// have the group.
    public static func container(ofGroup group: String) -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appending(path: "Library/Application Support/Handoff", directoryHint: .isDirectory)
    }

    /// The container in the App Group that the app or the extension names in its Info.plist.
    public static func container(for bundle: Bundle) -> URL? {
        guard let group = bundle.object(forInfoDictionaryKey: "AppGroup") as? String, !group.isEmpty else { return nil }
        return container(ofGroup: group)
    }

    /// `nil` when there is none, and also when it is damaged or of another version: the app writes a new one.
    public static func read(from container: URL) -> HandoffDescriptor? {
        guard let data = try? Data(contentsOf: file(in: container)),
            let descriptor = try? JSONDecoder().decode(Self.self, from: data), descriptor.version == currentVersion
        else { return nil }
        return descriptor
    }

    /// Replaces the stored one in one step.
    public func write(to container: URL) throws {
        try VaultStore.createDirectories(container.absoluteURL, fileSystem: PosixFileSystem())
        try VaultStore.excludeFromBackup(container)
        try JSONEncoder().encode(self).write(to: Self.file(in: container), options: .atomic)
    }

    public static func remove(from container: URL) throws { try PosixFileSystem().remove(file(in: container)) }

    private static func file(in container: URL) -> URL { container.appending(path: "vault.json") }
}
