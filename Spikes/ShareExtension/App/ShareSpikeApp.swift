import ShareSpikeKit
import SwiftUI

@main
struct ShareSpikeApp: App {
    var body: some Scene {
        WindowGroup { GuideView() }
    }
}

/// Instructions step by step and the results.
private struct GuideView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var records: [RunRecord] = []
    @State private var isPreparing = false
    @State private var asksToDelete = false

    // swiftlint:disable line_length
    private let steps: [LocalizedStringKey] = [
        "Files: open On My iPhone > Share Spike. Share photo-12, photo-24, photo-48, document, text and large-2GB one by one, each time to Share Spike. Wait for “Finished”, then tap “Close”.",
        "Photos: share one photo, then a video of about 2 GB, then a video that is only in iCloud. Close these with “Close and ask for time” and then wait half a minute.",
        "Another app: share a PDF or a photo, for example from Mail or Messages. When it has finished, tap “Close”.",
        "Closing: share large-2GB again and close the sheet by a swipe while it is encrypting. Then wait a minute.",
        "Screen: start a screen recording and share the text. Then stop it, mirror the screen with AirPlay and share the text again.",
        "Come back here, tap “Copy the results” and send them. Then tap “Delete everything” and delete the app.",
    ]
    // swiftlint:enable line_length

    var body: some View {
        List {
            Section("1. Preparation") {
                Button("Prepare the test", action: prepare).disabled(isPreparing)
                if isPreparing {
                    Label {
                        Text("Preparing, please wait")
                    } icon: {
                        ProgressView()
                    }
                }
                Text("Creates a made-up key and made-up files. Needs 5 GB of free space.").font(.footnote)
            }
            Section("2. Measurement") {
                ForEach(steps.indices, id: \.self) { index in
                    Label {
                        Text(steps[index])
                    } icon: {
                        Text(verbatim: "\(index + 1)").bold()
                    }
                }
            }
            Section("3. Results") {
                Button("Copy the results") { UIPasteboard.general.string = report }.disabled(records.isEmpty)
                ShareLink("Share the results", item: report).disabled(records.isEmpty)
                Button("Delete everything", role: .destructive) { asksToDelete = true }
                    .disabled(isPreparing)
                    .confirmationDialog("Delete the key, the files and the results?", isPresented: $asksToDelete) {
                        Button("Delete everything", role: .destructive) {
                            Preparation.deleteEverything()
                            reload()
                        }
                    }
                Text(verbatim: report).font(.caption.monospacedDigit())
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in if phase == .active { reload() } }
    }

    private func prepare() {
        isPreparing = true
        Task {
            await Preparation.run()
            isPreparing = false
            reload()
        }
    }

    private func reload() { records = RunJournal.records(from: SharedItems.all(in: SharedItems.results)) }

    private var report: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let runs = records.enumerated().map { index, record in
            var lines = ["#\(index + 1) \(record.title), \(record.start.formatted(date: .omitted, time: .standard))"]
            lines += record.lines.map { "  \(secondsText($0.seconds))  \($0.text)" }
            if !record.isFinished {
                lines.append("  " + String(localized: "NOT FINISHED: it ended or was closed after the last line"))
            }
            if let seconds = record.secondsAfterClosing {
                lines.append("  " + String(localized: "Ran for \(secondsText(seconds)) after closing"))
            }
            return lines.joined(separator: "\n")
        }
        return (["iOS \(version.majorVersion).\(version.minorVersion), \(Self.model)"] + runs).joined(separator: "\n\n")
    }

    private static var model: String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: system.machine) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) ?? "?" }
    }
}
