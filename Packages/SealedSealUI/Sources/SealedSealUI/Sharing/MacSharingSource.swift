#if os(macOS)
import AppKit
import CoreAudio

/// Mirroring of the displays and the default audio output of the Mac. No public API tells that another app records or
/// shares the screen.
@MainActor
public final class MacSharingSource: SharingSource {
    private let appCenter: NotificationCenter

    public convenience init() { self.init(appCenter: .default) }

    init(appCenter: NotificationCenter) {
        self.appCenter = appCenter
    }

    public func screen() -> SharingVerdict {
        // Unlike `NSScreen.screens`, this list also contains the mirrored displays.
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return .unclear }
        return SharingVerdict(captures: ids.prefix(Int(count)).map { CGDisplayIsInMirrorSet($0) != 0 })
    }

    public func audio() -> SharingVerdict {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard
            let device: AudioObjectID = Self.value(
                of: kAudioHardwarePropertyDefaultOutputDevice, on: system, initial: kAudioObjectUnknown),
            device != kAudioObjectUnknown,
            let transport: UInt32 = Self.value(of: kAudioDevicePropertyTransportType, on: device, initial: 0)
        else { return .unclear }
        let kind = AudioOutput.Kind(transportType: transport)
        return SharingVerdict(outputs: [AudioOutput(kind: kind, name: kind == .airPlay ? Self.name(of: device) : "")])
    }

    /// The observers stay until the app ends.
    public func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) {
        for name in [NSApplication.didChangeScreenParametersNotification, NSApplication.didBecomeActiveNotification] {
            _ = appCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onChange() }
            }
        }
        var address = Self.address(of: kAudioHardwarePropertyDefaultOutputDevice)
        let listener: @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void = { _, _ in
            MainActor.assumeIsolated { onChange() }
        }
        // When it fails, the state is still read before unlocking and when the app becomes active.
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
    }

    private static func name(of device: AudioObjectID) -> String {
        let name: Unmanaged<CFString>?? = value(of: kAudioObjectPropertyName, on: device, initial: nil)
        return name.flatMap { $0 }.map { $0.takeRetainedValue() as String } ?? ""
    }

    private static func value<T>(of selector: AudioObjectPropertySelector, on id: AudioObjectID, initial: T) -> T? {
        var address = address(of: selector)
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    private static func address(of selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}

extension AudioOutput.Kind {
    init(transportType: UInt32) {
        switch transportType {
        case kAudioDeviceTransportTypeAirPlay: self = .airPlay
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: self = .bluetooth
        default: self = .other
        }
    }
}
#endif
