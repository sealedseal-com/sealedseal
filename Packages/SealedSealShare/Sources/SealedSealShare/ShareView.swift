import SwiftUI

/// The sheet of the share extension. `close` ends the extension; it is offered only when nothing runs.
public struct ShareView: View {
    private let model: ShareModel
    private let close: () -> Void

    public init(model: ShareModel, close: @escaping () -> Void) {
        self.model = model
        self.close = close
    }

    public var body: some View {
        VStack(spacing: 0) {
            Text(.share("Save to the vault")).font(.headline).padding()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(model.files) { FileRow(file: $0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            footer.padding()
        }
        .preferredColorScheme(.dark)
    }

    private var footer: some View {
        VStack(spacing: 12) {
            VStack(spacing: 8) {
                switch model.phase {
                case .asking: Text(.share("Waiting for Face ID or Touch ID"))
                case .saving: Text(.share("Keep this sheet open until everything is saved."))
                case .finished(let reason):
                    if let reason { Text(reason.message) }
                    if model.savedCount > 0 {
                        Text(
                            .share(
                                "Saved files appear in the vault after you unlock SealedSeal. Keep the originals until then."
                            ))
                    }
                }
            }
            .font(.callout)
            .multilineTextAlignment(.center)
            if model.canRepeat {
                Button {
                    model.start()
                } label: {
                    label(.share("Try Again"))
                }.buttonStyle(.borderedProminent)
            }
            if model.isFinished {
                Button(action: close) { label(.share("Close")) }.buttonStyle(.bordered)
            } else {
                Button(role: .cancel) {
                    model.cancel()
                } label: {
                    label(.share("Cancel"))
                }.buttonStyle(.bordered)
            }
        }
    }

    private func label(_ text: LocalizedStringResource) -> some View {
        Text(text).frame(maxWidth: .infinity)
    }
}

private struct FileRow: View {
    let file: ShareModel.File

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let name = file.name { Text(verbatim: name) } else { Text(.share("File \(file.id + 1)")) }
            }
            .lineLimit(1).truncationMode(.middle)
            switch file.state {
            case .waiting: note(.share("Waiting"))
            case .delivering(let part):
                note(.share("Waiting for the file from the other app"))
                if let part { ProgressView(value: part) } else { ProgressView().controlSize(.small) }
            case .encrypting(let part):
                note(.share("Encrypting"))
                ProgressView(value: part)
            case .saved:
                Label {
                    note(.share("Saved"))
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                }
            case .failed(let problem):
                Label {
                    note(problem.message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
            case .cancelled: note(.share("Not saved"))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: LocalizedStringResource) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
    }
}
