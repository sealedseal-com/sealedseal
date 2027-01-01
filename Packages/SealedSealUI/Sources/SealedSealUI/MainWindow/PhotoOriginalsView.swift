import SwiftUI

/// The part of the result of an import that is about the originals in Photos, with the buttons of the sheet.
struct PhotoOriginalsView: View {
    let model: VaultBrowser
    let outcome: ImportOutcome

    var body: some View {
        switch outcome.photoDeletion {
        case .asking:
            keptPhotos(outcome.photosKeptFromStart)
            if outcome.photosToOffer.isEmpty {
                confirmation
            } else {
                note(.mainWindow("Delete the originals from Photos? Each one is first compared with the vault."))
                note(
                    .mainWindow(
                        "Deleted photos stay in Recently Deleted for a time. With iCloud Photos they disappear from your other devices too."
                    ))
                buttons {
                    Button(.mainWindow("Delete from Photos")) { Task { await model.deletePhotoOriginals() } }
                        .buttonStyle(.themeSecondary)
                    keepButton
                }
            }
        case .checking:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(.mainWindow("Checking the originals…"))
            }
            buttons { keepButton }
        case .finished(let deleted, let kept, let problem):
            if deleted > 0 { note(.mainWindow("\(deleted) originals were deleted from Photos.")) }
            if let problem { note(problem.message) }
            keptPhotos(kept)
            confirmation
        }
    }

    private var keepButton: some View {
        Button(.mainWindow("Keep in Photos")) { model.keepOriginals() }
            .buttonStyle(.themePrimary)
            .keyboardShortcut(.defaultAction)
    }

    private var confirmation: some View {
        Button(.common("OK")) { model.keepOriginals() }
            .buttonStyle(.themePrimary)
            .keyboardShortcut(.defaultAction)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// Below each other when they do not fit, as in Czech on a narrow iPhone or with large text.
    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12, content: content)
            VStack(alignment: .trailing, spacing: 12, content: content)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func note(_ text: LocalizedStringResource) -> some View {
        Text(text).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func keptPhotos(_ photos: [KeptPhoto]) -> some View {
        if !photos.isEmpty {
            Text(.mainWindow("These originals stay in Photos:")).font(Theme.Fonts.bodyEmphasized)
            ViewThatFits(in: .vertical) {
                rows(of: photos)
                ScrollView { rows(of: photos) }
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func rows(of photos: [KeptPhoto]) -> some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(Array(photos.enumerated()), id: \.offset) { _, photo in
                ImportResultRow(name: photo.name, message: photo.reason.message)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension PhotoKeepReason {
    var message: LocalizedStringResource {
        switch self {
        case .notFound: .mainWindow("It could not be found in Photos for certain.")
        case .livePhoto: .mainWindow("The video of this Live Photo is not in the vault.")
        case .edited: .mainWindow("It was edited and not all its versions are in the vault.")
        case .rawPair: .mainWindow("It is a pair of RAW and JPEG and only one of them is in the vault.")
        case .burst: .mainWindow("It belongs to a burst and the rest of it is not in the vault.")
        case .otherParts: .mainWindow("It has other parts that are not in the vault.")
        case .different: .mainWindow("The original is not the same as the file in the vault.")
        case .notCompared: .mainWindow("It could not be compared with the file in the vault.")
        case .notDeletable: .mainWindow("Photos does not allow deleting it.")
        }
    }
}

extension PhotoDeletion.Problem {
    var message: LocalizedStringResource {
        switch self {
        case .refusedAccess:
            .mainWindow(
                "SealedSeal has no access to Photos, so nothing was deleted. Allow full access in Settings, or delete them in Photos."
            )
        case .limitedAccess:
            .mainWindow(
                "SealedSeal has limited access to Photos, so nothing was deleted. Allow full access in Settings, or delete them in Photos."
            )
        case .cancelled: .mainWindow("Nothing was deleted from Photos.")
        case .failed: .mainWindow("Photos could not delete the originals. Delete them in Photos.")
        }
    }
}
