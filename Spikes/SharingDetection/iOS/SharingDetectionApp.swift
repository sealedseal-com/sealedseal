import SwiftUI

@main
struct SharingDetectionApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

private struct RootView: View {
    @Environment(\.isSceneCaptured) private var isSceneCaptured
    @State private var probe: PhoneProbe
    @State private var monitor: Monitor

    init() {
        let probe = PhoneProbe()
        _probe = State(initialValue: probe)
        _monitor = State(initialValue: Monitor(probe: probe))
    }

    var body: some View {
        MonitorView(monitor: monitor)
            .onChange(of: isSceneCaptured, initial: true) { _, captured in
                probe.isSceneCaptured = captured
                monitor.start()
                monitor.refresh(after: "SwiftUI isSceneCaptured")
            }
    }
}
