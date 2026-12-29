import AppKit
import CoreAudio

/// Mac: displays and mirroring from Core Graphics, the default output device from Core Audio.
/// No public API says that another process captures the screen, see docs/spikes/sharing-and-blur.md.
@MainActor
final class MacProbe: SystemProbe {
    private var token: (any NSObjectProtocol)?

    func read() -> [Reading] {
        [mirroring()] + displays() + [
            Reading(name: "Capture by another app", value: "no public API", verdict: .unclear),
            session(),
            audioOutput(),
        ]
    }

    func observe(_ onEvent: @escaping @MainActor @Sendable (String) -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onEvent("didChangeScreenParameters") }
        }
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        let listener: @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void = { _, _ in
            MainActor.assumeIsolated { onEvent("defaultOutputDevice") }
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        let status = AudioObjectAddPropertyListenerBlock(system, &address, .main, listener)
        if status != noErr { onEvent("defaultOutputDevice listener failed (\(status))") }
    }

    // MARK: - Screen

    /// Unlike `NSScreen.screens`, the online list also contains the mirrored displays.
    private func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private func mirroring() -> Reading {
        let isMirrored = onlineDisplays().contains { CGDisplayIsInMirrorSet($0) != 0 }
        return Reading(
            name: "Display mirroring", value: isMirrored ? "mirrored" : "not mirrored",
            verdict: isMirrored ? .shared : .notShared)
    }

    private func displays() -> [Reading] {
        onlineDisplays().enumerated().map { index, id in
            let screen = NSScreen.screens.first {
                $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == id
            }
            var parts = [screen?.localizedName ?? "no NSScreen"]
            parts.append(CGDisplayIsBuiltin(id) != 0 ? "built-in" : "external")
            if CGDisplayIsInMirrorSet(id) != 0 {
                parts.append(CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay ? "mirror source" : "mirror copy")
            }
            parts.append("vendor \(CGDisplayVendorNumber(id)), model \(CGDisplayModelNumber(id))")
            return Reading(name: "Display", number: index + 1, value: parts.joined(separator: ", "))
        }
    }

    private func session() -> Reading {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let onConsole = session?[kCGSessionOnConsoleKey as String] as? Bool
        return Reading(name: "Login session on console", value: onConsole.map { $0 ? "yes" : "no" } ?? "unknown")
    }

    // MARK: - Audio

    private func audioOutput() -> Reading {
        let name = "Audio output device"
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard
            let device: AudioObjectID = Self.value(
                of: kAudioHardwarePropertyDefaultOutputDevice, on: system, initial: kAudioObjectUnknown),
            device != kAudioObjectUnknown
        else { return Reading(name: name, value: "none", verdict: .unclear) }

        // A multi-output device can hide an AirPlay device inside.
        let parts = Self.subdevices(of: device)
        var value = Self.describe(device)
        if !parts.isEmpty { value += " = " + parts.map(Self.describe).joined(separator: " + ") }
        let transports = (parts.isEmpty ? [device] : parts).map(Self.transport)
        return Reading(name: name, value: value, verdict: Self.verdict(for: transports))
    }

    private static func verdict(for transports: [UInt32]) -> Verdict {
        let remote: Set<UInt32> = [
            kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeRemoteScreen,
            kAudioDeviceTransportTypeRemoteStreaming,
        ]
        let local: Set<UInt32> = [
            kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
        ]
        if transports.contains(where: remote.contains) { return .shared }
        return transports.allSatisfy(local.contains) ? .notShared : .unclear
    }

    private static func describe(_ device: AudioObjectID) -> String {
        let name: Unmanaged<CFString>?? = value(of: kAudioObjectPropertyName, on: device, initial: nil)
        let text = name.flatMap { $0 }.map { $0.takeRetainedValue() as String } ?? "unnamed"
        return "\(text) (\(fourCharacters(transport(of: device))))"
    }

    private static func transport(of device: AudioObjectID) -> UInt32 {
        value(of: kAudioDevicePropertyTransportType, on: device, initial: 0) ?? kAudioDeviceTransportTypeUnknown
    }

    private static func subdevices(of device: AudioObjectID) -> [AudioObjectID] {
        var address = address(kAudioAggregateDevicePropertyActiveSubDeviceList)
        var size: UInt32 = 0
        guard AudioObjectHasProperty(device, &address),
            AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func value<T>(of selector: AudioObjectPropertySelector, on id: AudioObjectID, initial: T) -> T? {
        var address = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Core Audio constants are four characters, for example `airp`, `blue` or `bltn`.
    private static func fourCharacters(_ code: UInt32) -> String {
        guard code != 0 else { return "unknown" }
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
        return String(bytes: bytes, encoding: .ascii) ?? String(code)
    }
}
