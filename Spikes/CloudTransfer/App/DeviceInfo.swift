import Foundation
import Network

/// What the results say about the device. The name of the device and of the network are left out on purpose.
final class DeviceInfo: Sendable {
    private let monitor = NWPathMonitor()

    init() { monitor.start(queue: .global(qos: .utility)) }

    deinit { monitor.cancel() }

    var network: String {
        let path = monitor.currentPath
        guard path.status == .satisfied else { return "offline" }
        let types: [(NWInterface.InterfaceType, String)] = [
            (.wifi, "Wi-Fi"), (.cellular, "mobile"), (.wiredEthernet, "cable"), (.other, "VPN or other"),
        ]
        return types.filter { path.usesInterfaceType($0.0) }.map(\.1).joined(separator: " + ")
    }

    static var description: String {
        #if os(macOS)
        let (key, system) = ("hw.model", "macOS")
        #else
        let (key, system) = ("hw.machine", "iOS")
        #endif
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        var model = [UInt8](repeating: 0, count: size)
        sysctlbyname(key, &model, &size, nil, 0)
        let name = String(bytes: model.prefix { $0 != 0 }, encoding: .utf8) ?? "unknown"
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled ? ", LOW POWER MODE" : ""
        return "\(name), \(system) \(version.majorVersion).\(version.minorVersion)\(lowPower)"
    }
}
