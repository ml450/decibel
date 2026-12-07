import Foundation

/// What the Bluetooth menu's ⓘ knows about a device: its type and firmware, read the way System
/// Information reads them.
enum DeviceDetails {
    struct Bluetooth: Sendable {
        var type: String?
        var firmware: String?
    }

    /// "27.0", or "27.0.1".
    static var macOS: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
                                  : "\(v.majorVersion).\(v.minorVersion)"
    }

    /// From `system_profiler SPBluetoothDataType -json`, by address ("80:99:E7:1C:41:62"). Takes a second
    /// or so, off the main thread; nil if it isn't listed.
    static func bluetooth(address: String) async -> Bluetooth? {
        await Task.detached(priority: .userInitiated) { () -> Bluetooth? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            process.arguments = ["SPBluetoothDataType", "-json"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return parse(data, address: address)
        }.value
    }

    nonisolated static func parse(_ data: Data, address: String) -> Bluetooth? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let controllers = root["SPBluetoothDataType"] as? [[String: Any]] else { return nil }
        let wanted = address.uppercased()
        for controller in controllers {
            for (section, value) in controller where section.hasPrefix("device_") {
                guard let entries = value as? [[String: Any]] else { continue }
                for entry in entries {
                    for (_, info) in entry {
                        guard let info = info as? [String: Any],
                              (info["device_address"] as? String)?.uppercased() == wanted else { continue }
                        return Bluetooth(type: info["device_minorType"] as? String,
                                         firmware: info["device_firmwareVersion"] as? String)
                    }
                }
            }
        }
        return nil
    }
}
