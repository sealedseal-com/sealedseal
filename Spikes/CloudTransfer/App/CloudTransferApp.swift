import CloudTransferKit
import SwiftUI

@main
struct CloudTransferApp: App {
    @State private var model = SpikeModel()

    var body: some Scene {
        WindowGroup { SpikeView(model: model) }
    }
}

struct SpikeView: View {
    @Bindable var model: SpikeModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var asksToDelete = false

    var body: some View {
        Form {
            statusSection
            measurementSection
            Section("Cleanup") {
                Button("Delete everything in iCloud", role: .destructive) { asksToDelete = true }
                    .confirmationDialog("Delete everything the spike created in iCloud?", isPresented: $asksToDelete) {
                        Button("Delete everything in iCloud", role: .destructive, action: model.deleteEverything)
                    }
            }
            .disabled(model.isRunning)
            transferSection
            logSection
        }
        .formStyle(.grouped)
        .monospacedDigit()
        .onChange(of: scenePhase) { _, phase in
            model.note("app is \(phase)")
            #if os(iOS)
            if phase == .background { model.leftScreen() }
            #endif
        }
    }

    private var statusSection: some View {
        Section("Status") {
            Text(statusText).font(.headline).foregroundStyle(isProblem ? .red : .primary)
            if let series = model.unfinishedSeries {
                Text("Step \(series.results.count + 1) of \(series.steps.count)")
            }
            if let job = model.job {
                ProgressView(value: Double(job.done.count), total: Double(max(1, job.unitCount)))
                LabeledContent("Transferred") {
                    Text(verbatim: "\(bytes(job.doneBytes)) / \(bytes(job.totalBytes))")
                }
                LabeledContent("Average speed") { Text(verbatim: "\(bytes(Int(job.bytesPerSecond)))/s") }
                LabeledContent("Running time") {
                    Text(Duration.seconds(job.seconds), format: .time(pattern: .hourMinuteSecond))
                }
            }
            ForEach(model.catalog?.parts ?? [], id: \.kind) { part in
                LabeledContent(part.kind == .entries ? "Entries" : "Thumbnails") {
                    Text(
                        verbatim: "\(part.complete), \(part.seconds.formatted(.number.precision(.fractionLength(1)))) s"
                    )
                }
            }
            if model.isRunning { Button("Pause", action: model.pause) }
            if model.canResume {
                Button("Resume", action: model.resume)
                Button("Discard the unfinished work", role: .destructive, action: model.discard)
            }
        }
    }

    private var measurementSection: some View {
        Section("Measurement") {
            Group {
                Button("1. Measure as the first device", action: model.measureAsFirstDevice)
                Button("2. Measure as the second device", action: model.measureAsSecondDevice)
            }
            .disabled(model.isRunning || model.canResume)
            Group {
                Button("Copy the results", action: model.copyResults)
                ShareLink("Share the results", item: model.results)
            }
            .disabled(model.measurements.isEmpty)
        }
    }

    private var transferSection: some View {
        Section("Optional") {
            Button("Measure only the first sync", action: model.measureFirstSync)
            Button("Check iCloud account", action: model.checkAccount)
            Picker("Total size", selection: $model.totalMegabytes) {
                ForEach([20, 100, 500, 1024, 2048, 5120], id: \.self) { Text(verbatim: bytes($0 << 20)).tag($0) }
            }
            Picker("Chunk size", selection: $model.chunkMegabytes) {
                ForEach([1, 2, 4, 8, 16, 32], id: \.self) { Text(verbatim: "\($0) MiB").tag($0) }
            }
            Stepper(value: $model.parallel, in: 1...6) {
                LabeledContent("Chunks at once") { Text(verbatim: "\(model.parallel)") }
            }
            #if os(iOS)
            Toggle("Continue in the background", isOn: $model.continuesInBackground)
            #endif
            Button("Upload", action: model.upload)
            Button("Download the last upload", action: model.download)
        }
        .disabled(model.isRunning || model.canResume)
    }

    private var logSection: some View {
        Section("Log") {
            ShareLink("Share the log", item: model.log.joined(separator: "\n"))
            Button("Clear the log", role: .destructive, action: model.clearLog)
            ForEach(Array(model.log.suffix(200).enumerated().reversed()), id: \.offset) { _, line in
                Text(verbatim: line).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }

    private var isProblem: Bool { [.failed, .storageFull, .notReady, .noAccount].contains(model.status) }

    private var statusText: LocalizedStringKey {
        switch model.status {
        case .idle: "Ready"
        case .running: "Running"
        case .paused: "Paused"
        case .storageFull: "iCloud storage is full. Nothing was lost, free some space and resume."
        case .notReady: "The first device has not finished its part yet"
        case .noAccount: "Turn on iCloud on this device first"
        case .failed: "Failed, see the log"
        case .finished: "Finished"
        }
    }

    private func bytes(_ count: Int) -> String { count.formatted(.byteCount(style: .memory)) }
}
