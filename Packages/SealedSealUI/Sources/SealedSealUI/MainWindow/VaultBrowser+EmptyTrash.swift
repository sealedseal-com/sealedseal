import SealedSealCore
import SwiftUI

/// How many items the emptying of the trash has dealt with.
public struct EmptyTrashProgress: Equatable, Sendable {
    public var finished = 0
    public let total: Int
}

extension VaultBrowser {
    /// Each batch is one durable change of the vault, and between them the rest of the app gets its turn.
    static let trashBatchSize = 100

    public var canEmptyTrash: Bool { isLoaded && !isTrashEmpty && emptyTrashProgress == nil }

    /// What to ask the user about, `nil` when there is nothing to empty.
    func trashToEmpty() async -> TrashContents? {
        guard canEmptyTrash else { return nil }
        do {
            let contents = try await service.trashContents()
            guard !isLocked, emptyTrashProgress == nil else { return nil }
            if !contents.items.isEmpty { return contents }
            await reload()
        } catch { report(error) }
        return nil
    }

    /// Cannot be undone; the interface asks first. One failure does not stop the rest. After a lock the rest stays in the
    /// trash.
    func emptyTrash(_ contents: TrashContents) async {
        guard !isLocked, emptyTrashProgress == nil else { return }
        emptyTrashProgress = EmptyTrashProgress(total: contents.items.count)
        var (failure, leftCount): ((any Error)?, Int) = (nil, 0)
        for start in stride(from: 0, to: contents.items.count, by: Self.trashBatchSize) {
            let batch = Array(contents.items[start...].prefix(Self.trashBatchSize))
            let failures = await deleteBatch(batch, of: contents)
            // Also when the vault has been unlocked again meanwhile, in another window content.
            guard !isLocked else { return }
            failure = failure ?? failures.first
            leftCount += failures.count
            emptyTrashProgress?.finished += batch.count
        }
        emptyTrashProgress = nil
        if let failure { problem = .trashNotEmptied(count: leftCount, VaultError(failure)) }
        await reload()
    }

    /// Returns an error for each item that stays. When the batch fails, its items are deleted one by one.
    private func deleteBatch(_ ids: [FileID], of contents: TrashContents) async -> [any Error] {
        do {
            try await service.deletePermanently(ids, of: contents)
            return []
        } catch {
            guard VaultError(error) != .locked else {
                report(error)
                return []
            }
            guard ids.count > 1 else { return [error] }
        }
        var failures: [any Error] = []
        for id in ids where !isLocked { failures += await deleteBatch([id], of: contents) }
        return failures
    }
}

/// Asks before it deletes anything. It stands alone, so it can be placed anywhere; the style comes from outside.
struct EmptyTrashButton<Title: View>: View {
    let model: VaultBrowser
    let onPrompt: (Prompt) -> Void
    @ViewBuilder let label: Title

    var body: some View {
        Button {
            Task { if let contents = await model.trashToEmpty() { onPrompt(.emptyTrash(contents)) } }
        } label: {
            label
        }
        .disabled(!model.canEmptyTrash)
    }
}

extension EmptyTrashButton where Title == Label<Text, Image> {
    init(model: VaultBrowser, onPrompt: @escaping (Prompt) -> Void) {
        self.init(model: model, onPrompt: onPrompt) {
            Label {
                Text(.mainWindow("Empty Trash"))
            } icon: {
                Image(systemName: "trash")
            }
        }
    }
}

/// In the status bar, because the user may go elsewhere meanwhile.
struct EmptyTrashStatus: View {
    let progress: EmptyTrashProgress

    var body: some View {
        HStack(spacing: 8) {
            Text(.mainWindow("Emptying the Trash…")).fixedSize()
            ThinProgressBar(value: part, height: 3).frame(width: 120)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(part, format: .percent.precision(.fractionLength(0))))
    }

    private var part: Double { Double(progress.finished) / Double(max(progress.total, 1)) }
}
