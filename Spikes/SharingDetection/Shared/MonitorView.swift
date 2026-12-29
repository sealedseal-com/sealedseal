import SwiftUI

/// Large readings that can be read from a distance, test buttons and the log.
struct MonitorView: View {
    let monitor: Monitor
    @State private var tone = TonePlayer()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(monitor.readings) { ReadingRow(reading: $0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            controls
            Divider()
            logList
        }
        .padding()
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack { buttons }
            VStack(alignment: .leading) { buttons }
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder private var buttons: some View {
        #if os(iOS)
        Button("Activate audio session") { run(tone.activateSession) }
            .disabled(tone.isSessionActive)
        #endif
        Button(tone.isPlaying ? "Stop tone" : "Play tone") { run(tone.isPlaying ? tone.stop : tone.play) }
        Button("Mark step") { monitor.add("――― step ―――") }
        Button("Copy log") { copyToClipboard(monitor.logText) }
        Button("Clear log", role: .destructive) { monitor.clearLog() }
    }

    private var logList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(monitor.log.reversed()) { entry in
                    Text(entry.line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func run(_ action: () -> String) {
        monitor.add(action())
        monitor.refresh(after: nil)
    }

    /// The log holds only the state of the system, never any content of a vault.
    private func copyToClipboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

private struct ReadingRow: View {
    let reading: Reading

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(reading.localizedTitle).font(.headline).foregroundStyle(.secondary)
            Text(localized(reading.value)).font(.title.bold())
            if let verdict = reading.verdict {
                Text(localized(verdict.rawValue)).font(.title3.bold()).foregroundStyle(color(of: verdict))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func color(of verdict: Verdict) -> Color {
        switch verdict {
        case .shared: .red
        case .notShared: .green
        case .unclear: .orange
        }
    }
}
