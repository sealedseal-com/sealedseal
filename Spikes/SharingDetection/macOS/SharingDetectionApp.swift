import SwiftUI

@main
struct SharingDetectionApp: App {
    @State private var monitor = Monitor(probe: MacProbe())

    var body: some Scene {
        Window("Sharing Spike", id: "main") {
            TabView {
                Tab("Sharing", systemImage: "rectangle.on.rectangle") { MonitorView(monitor: monitor) }
                Tab("Blur", systemImage: "eye.slash") { BlurView(monitor: monitor) }
            }
            .frame(minWidth: 640, minHeight: 640)
            .task { monitor.start() }
        }
    }
}
