import SwiftUI

/// Made-up content that is covered when the app stops being active. The question is what Mission Control shows.
struct BlurView: View {
    enum Cover: String, CaseIterable {
        case blur = "Blur"
        case opaque = "Opaque cover"
    }

    enum Trigger: String, CaseIterable {
        case appInactive = "App is not active"
        case windowNotKey = "Window is not key"
    }

    let monitor: Monitor
    @State private var cover = Cover.blur
    @State private var trigger = Trigger.appInactive
    @State private var isAppActive = NSApplication.shared.isActive
    @State private var isWindowKey = NSApplication.shared.keyWindow != nil

    private var isCovered: Bool {
        switch trigger {
        case .appInactive: !isAppActive
        case .windowNotKey: !isAppActive || !isWindowKey
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Cover", selection: $cover) {
                ForEach(Cover.allCases, id: \.self) { Text(localized($0.rawValue)) }
            }
            Picker("Cover when", selection: $trigger) {
                ForEach(Trigger.allCases, id: \.self) { Text(localized($0.rawValue)) }
            }
            content
                .blur(radius: isCovered && cover == .blur ? 40 : 0)
                .overlay { if isCovered && cover == .opaque { Rectangle().fill(.gray) } }
                .clipped()
        }
        .pickerStyle(.segmented)
        .padding()
        .onReceive(notification(NSApplication.willResignActiveNotification)) { _ in
            isAppActive = false
            monitor.add("blur: app willResignActive")
        }
        .onReceive(notification(NSApplication.didBecomeActiveNotification)) { _ in
            isAppActive = true
            monitor.add("blur: app didBecomeActive")
        }
        .onReceive(notification(NSWindow.didResignKeyNotification)) { _ in
            isWindowKey = false
            monitor.add("blur: window didResignKey")
        }
        .onReceive(notification(NSWindow.didBecomeKeyNotification)) { _ in
            isWindowKey = true
            monitor.add("blur: window didBecomeKey")
        }
        .onChange(of: isCovered) { _, covered in monitor.add("blur: content \(covered ? "covered" : "visible")") }
    }

    private var content: some View {
        VStack(spacing: 24) {
            Text("SECRET 4711").font(.system(size: 90, weight: .black))
            Text("Made-up content. If you can read this in a preview, the cover failed.").font(.title)
            HStack(spacing: 0) {
                ForEach([Color.red, .yellow, .green, .blue], id: \.self) { Rectangle().fill($0) }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.white)
        .foregroundStyle(.black)
    }

    private func notification(_ name: Notification.Name) -> NotificationCenter.Publisher {
        NotificationCenter.default.publisher(for: name)
    }
}
