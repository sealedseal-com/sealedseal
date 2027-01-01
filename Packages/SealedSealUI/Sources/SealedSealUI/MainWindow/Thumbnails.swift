import CoreGraphics
import Foundation
import SealedSealCore

/// Loads thumbnails for what is on the screen and keeps the ones used last, only in memory.
///
/// It belongs to one unlocked session; after `close()` it is empty for good.
@MainActor final class Thumbnails {
    enum Size {
        case row, tile

        /// The longer side in pixels, enough for the sharpest screens.
        var maximumSide: Double {
            switch self {
            case .row: 160
            case .tile: 384
            }
        }
    }

    private struct Key: Hashable {
        let id: FileID
        let size: Size
    }

    private struct Item {
        let image: CGImage
        let cost: Int
        var lastUse: Int
        let generation: Int
    }

    static let concurrentLoads = 4
    /// Also limits the number of tiny pictures.
    private static let minimumCost = 1 << 15

    let limit: Int
    /// The memory taken by the kept pictures in bytes.
    private(set) var cost = 0
    private let read: @Sendable (FileID) async throws -> Data?
    private var items: [Key: Item] = [:]
    private var useCount = 0
    /// Pictures of an older one are shown only until they are read again.
    private var generation = 0
    private var isClosed = false
    private var runningLoads = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// `read` returns a readable thumbnail as an image file, `nil` when there is none.
    init(limit: Int = 64 << 20, read: @escaping @Sendable (FileID) async throws -> Data?) {
        self.limit = limit
        self.read = read
    }

    func cached(_ id: FileID, _ size: Size) -> CGImage? {
        let key = Key(id: id, size: size)
        guard let image = items[key]?.image else { return nil }
        useCount += 1
        items[key]?.lastUse = useCount
        return image
    }

    /// `nil` when there is no thumbnail, it is damaged, or the calling task was cancelled before its turn came.
    func load(_ id: FileID, _ size: Size) async throws -> CGImage? {
        let key = Key(id: id, size: size)
        if let image = cached(id, size), items[key]?.generation == generation { return image }
        await beginLoad()
        defer { endLoad() }
        // A fast scroll leaves many requests behind for what is no longer on the screen.
        guard !Task.isCancelled, !isClosed else { return nil }
        let generation = generation
        guard let data = try await read(id) else {
            // It was removed, so the kept one must not stand for it any more.
            for size in [Size.row, .tile] { drop(Key(id: id, size: size), upTo: generation) }
            return nil
        }
        guard !isClosed, let image = await Self.decode(data, maximumSide: size.maximumSide), !isClosed
        else { return nil }
        keep(image, for: key, generation)
        return image
    }

    /// Some of them have changed in the vault.
    func expire() { generation += 1 }

    /// Wipes everything. Loads that are still running end without a picture.
    func close() {
        isClosed = true
        items = [:]
        cost = 0
    }

    /// Outside the main actor.
    nonisolated static func decode(_ data: Data, maximumSide: Double) async -> CGImage? {
        autoreleasepool { try? PhotoDecoder.decode(data, maximumSide: maximumSide) }
    }

    private func keep(_ image: CGImage, for key: Key, _ generation: Int) {
        let newCost = max(image.bytesPerRow * image.height, Self.minimumCost)
        useCount += 1
        cost += newCost - (items[key]?.cost ?? 0)
        items[key] = Item(image: image, cost: newCost, lastUse: useCount, generation: generation)
        while cost > limit, let oldest = items.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            items[oldest.key] = nil
            cost -= oldest.value.cost
        }
    }

    private func drop(_ key: Key, upTo generation: Int) {
        guard let item = items[key], item.generation <= generation else { return }
        items[key] = nil
        cost -= item.cost
    }

    private func beginLoad() async {
        if runningLoads < Self.concurrentLoads {
            runningLoads += 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    /// Hands the turn over to the next waiting load, if there is one.
    private func endLoad() {
        if waiting.isEmpty { runningLoads -= 1 } else { waiting.removeFirst().resume() }
    }
}

extension VaultBrowser {
    /// `nil` when there is none, for any reason: the icon of the type is then shown, never an error.
    func thumbnail(of entry: CatalogEntry, _ size: Thumbnails.Size) async -> CGImage? {
        guard !isLocked, entry.kind.canHaveThumbnail else { return nil }
        do { return try await thumbnails.load(entry.id, size) } catch {
            if error as? VaultError == .locked { report(error) }
            return nil
        }
    }
}

extension EntryKind {
    fileprivate var canHaveThumbnail: Bool {
        switch self {
        case .photo, .video, .pdf, .folder: true
        case .text, .other: false
        }
    }
}
