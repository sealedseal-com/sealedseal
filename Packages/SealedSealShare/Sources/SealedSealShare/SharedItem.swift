import Foundation
import SealedSealCore
import SealedSealDelivery
import SealedSealStorage
import Synchronization
import UniformTypeIdentifiers

/// One file another app shares. The file itself comes only when it is asked for, and it may take long.
public protocol SharedItem: Sendable {
    /// What the other app calls it, before it is delivered.
    var name: String? { get }
    /// Not a link, a piece of text or a folder.
    var isFile: Bool { get }
    /// The usual one of the type, `nil` when it has none. For names that come without one.
    var fileExtension: String? { get }
    /// Asks for the file and runs `body` with it. The file may be a copy that the system deletes when `body` ends, so it
    /// must be read only there. `progress` gets the delivered part from 0 to 1, `nil` when it is not known, on any thread.
    ///
    /// A cancellation ends the waiting for the file at once. When `body` already runs, it is cancelled and awaited.
    func withFile(
        progress: @escaping @Sendable (Double?) -> Void, _ body: @escaping @Sendable (URL) async throws -> Void
    ) async throws
}

extension SharedItem {
    /// The name for the vault: the one the sheet shows, with an extension that says what was really delivered.
    func savedName(delivered: URL, on date: Date = .now) -> String {
        DeliveredName.name(suggested: name, typeExtension: fileExtension, delivered: delivered, on: date) { kind in
            switch kind {
            case .photo: String(localized: .share("Photo"))
            case .video: String(localized: .share("Video"))
            default: String(localized: .share("File"))
            }
        }
    }
}

private final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}

/// A file from the share sheet.
public struct ProvidedItem: SharedItem {
    /// It may be used from any thread, but is not marked so.
    private nonisolated(unsafe) let provider: NSItemProvider
    /// The first one is the closest to the original.
    private let type: UTType?
    private let access: ScopedAccess
    /// The type was that of the text next to the address and says nothing about the file.
    private let isCaptionType = Flag()

    public init(_ provider: NSItemProvider) { self.init(provider, access: ScopedAccess()) }

    init(_ provider: NSItemProvider, access: ScopedAccess) {
        self.provider = provider
        self.access = access
        type = Self.fileType(of: provider.registeredContentTypes)
    }

    /// The type to ask for, `nil` when it is not a file. The activation rule in the `Info.plist` of the extension says
    /// the same.
    ///
    /// Apps register a link as a URL and a selected text as text in UTF-8, which is not the type of any file. A text in
    /// another type can be a file.
    static func fileType(of types: [UTType]) -> UTType? {
        let hasFileURL = types.contains(.fileURL)
        guard hasFileURL || !types.contains(.utf8PlainText) else { return nil }
        let isLink = !hasFileURL && types.contains { $0.conforms(to: .url) }
        let files = types.filter {
            $0.conforms(to: .data) && !$0.conforms(to: .url) && !(isLink && $0.conforms(to: .text))
        }
        // A type without an extension is often one that only the other app understands.
        return files.first { $0.preferredFilenameExtension != nil } ?? files.first ?? (hasFileURL ? .fileURL : nil)
    }

    /// Types of a text that is not said to be anything more. A table or a contact has a type of its own.
    private static let plainTexts: Set<UTType> = [
        .text, .plainText, .utf8PlainText, .utf16PlainText, .utf16ExternalPlainText,
    ]

    private enum Delivered {
        case file, notAFile
        /// Perhaps only a text about the file, whose address is there too.
        case textWithAddress
    }

    /// Another app can give a caption or a link where a file is expected. What cannot be a file must not be saved, because
    /// the user would believe that the file is safe.
    private func check(_ url: URL, isInPlace: Bool, as type: UTType) -> Delivered {
        guard !isInPlace else { return .file }
        let isTemporary = DeliveredName.isTemporary(url.lastPathComponent)
        // With a suggested name the delivered one says nothing about where the content comes from.
        let isProven = !isTemporary && provider.suggestedName == nil
        let hasAddress = provider.registeredContentTypes.contains(.fileURL)
        if type.conforms(to: .text), hasAddress, !isProven { return .textWithAddress }
        if isTemporary, Self.plainTexts.contains(type) { return .notAFile }
        return Self.isArchivedText(url) ? .notAFile : .file
    }

    /// A string or a link that an app gives as an item of another type comes as an archive of that object.
    private static func isArchivedText(_ url: URL) -> Bool {
        let start = Data("bplist00".utf8)
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        // Longer ones are not texts about a file, and the memory of an extension is small.
        let limit = 4 * 1024 * 1024
        guard (try? file.read(upToCount: start.count)) == start, let size = try? file.seekToEnd(), size <= limit,
            (try? file.seek(toOffset: 0)) != nil, let data = try? file.readToEnd()
        else { return false }
        return (try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSString.self, NSURL.self], from: data)) != nil
    }

    public var name: String? { provider.suggestedName.flatMap { DeliveredName.isTemporary($0) ? nil : $0 } }
    public var isFile: Bool { type != nil }
    public var fileExtension: String? { isCaptionType.isSet ? nil : type?.preferredFilenameExtension }

    public func withFile(
        progress: @escaping @Sendable (Double?) -> Void, _ body: @escaping @Sendable (URL) async throws -> Void
    ) async throws {
        guard let type else { throw StorageError.notARegularFile }
        try await FileDelivery(access: access, body).run(progress: progress) { delivery in
            // The content of this type would be the address, not the file.
            guard type != .fileURL else { return loadByAddress(delivery) }
            // In place when the other app allows it. Otherwise the system makes a copy, which only it handles.
            return provider.loadInPlaceFileRepresentation(forTypeIdentifier: type.identifier) { url, inPlace, _ in
                receive(url, isInPlace: inPlace, as: type, for: delivery)
            }
        }
    }

    private func receive(_ url: URL?, isInPlace: Bool, as type: UTType, for delivery: FileDelivery) {
        switch url.map({ check($0, isInPlace: isInPlace, as: type) }) {
        case .file?, nil: delivery.deliver(url, problem: StorageError.sourceUnreadable)
        case .notAFile?: delivery.deliver(nil, problem: StorageError.notARegularFile)
        case .textWithAddress?:
            isCaptionType.set()
            // Short, so its progress is not followed.
            _ = loadByAddress(delivery)
        }
    }

    private func loadByAddress(_ delivery: FileDelivery) -> Progress {
        provider.loadObject(ofClass: URL.self) { url, _ in
            delivery.deliver(url, problem: StorageError.sourceUnreadable)
        }
    }
}
