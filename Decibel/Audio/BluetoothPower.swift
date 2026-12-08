import AppKit
import IOBluetooth
import IOKit

/// Bluetooth on or off, for the switch on the device tile. Reading it is public API; turning it on or off
/// has only the system's own private call (the one blueutil uses), looked up at run time so a macOS without
/// it just falls back to opening Bluetooth settings.
enum BluetoothPower {
    static var isOn: Bool {
        IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
    }

    private typealias SetPower = @convention(c) (Int32) -> Int32

    private static let setPower: SetPower? = {
        guard let lib = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY),
              let sym = dlsym(lib, "IOBluetoothPreferenceSetControllerPowerState") else { return nil }
        return unsafeBitCast(sym, to: SetPower.self)
    }()

    /// False when it can't be switched from here.
    @discardableResult
    static func set(_ on: Bool) -> Bool {
        guard let setPower else { return false }
        _ = setPower(on ? 1 : 0)
        return true
    }

    /// What a connected Bluetooth device is: keyboards and mice are named first in the warning.
    enum Kind: Int, Comparable {
        case keyboard, mouse, trackpad, headphones, speaker, other   // most specific first

        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }

    /// Everything switching Bluetooth off would disconnect, each with what it is, and whether there is any
    /// other keyboard to switch it back on with (built in, or on a cable or receiver). A sleeping Magic
    /// Keyboard isn't connected at that moment, so a Mac with no other keyboard is always asked about.
    private static func connected() -> (devices: [(name: String, kind: Kind)], otherKeyboard: Bool) {
        var found: [String: Kind] = [:]
        var order: [String] = []
        func add(_ name: String, _ kind: Kind) {
            if let known = found[name] { found[name] = min(known, kind); return }
            found[name] = kind
            order.append(name)
        }
        var otherKeyboard = false

        // Sound: headphones and speakers on Bluetooth.
        for device in OutputDeviceMonitor.outputDevices() where device.transport == .bluetooth {
            add(device.name, DeviceProfile.guessKind(name: device.name, transport: device.transport) == .headphones
                ? .headphones : .speaker)
        }

        // Input devices: readable without any permission.
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                func property(_ key: String) -> Any? {
                    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                var usages = property("DeviceUsagePairs") as? [[String: Int]] ?? []
                if let page = property("PrimaryUsagePage") as? Int, let usage = property("PrimaryUsage") as? Int {
                    usages.append(["DeviceUsagePage": page, "DeviceUsage": usage])
                }
                func has(_ page: Int, _ list: [Int]? = nil) -> Bool {
                    usages.contains { $0["DeviceUsagePage"] == page && (list == nil || list!.contains($0["DeviceUsage"] ?? -1)) }
                }
                let pages = Set(usages.compactMap { $0["DeviceUsagePage"] })
                let transport = property("Transport") as? String ?? ""
                if transport.localizedCaseInsensitiveContains("Bluetooth") {
                    // Headphones' play/pause and volume buttons alone: already listed above as sound.
                    guard !pages.isEmpty, !pages.isSubset(of: [12]) else { continue }
                    // A mouse can also say it's a keyboard (for its extra buttons), so pointing wins.
                    let kind: Kind = has(13) ? .trackpad : has(1, [1, 2]) ? .mouse : has(1, [6, 7]) ? .keyboard : .other
                    add(property("Product") as? String ?? L("A Bluetooth device"), kind)
                } else if has(1, [6, 7]), (property("Built-In") as? Bool) == true
                            || ["USB", "FIFO", "SPI", "I2C"].contains(transport) {
                    otherKeyboard = true
                }
            }
        }

        // Bluetooth's own list too, where it's allowed to answer (phones and computers stay out of it).
        for device in IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        where device.isConnected() && ![1, 2, 3].contains(device.deviceClassMajor) {
            add(device.name ?? L("A Bluetooth device"), device.deviceClassMajor == 4 ? .headphones : .other)
        }
        return (order.map { ($0, found[$0]!) }, otherKeyboard)
    }

    /// Asks first when Bluetooth is in use, or when it's the only way this Mac has a keyboard. True = go ahead.
    @MainActor
    static func confirmTurningOff() -> Bool {
        let (devices, otherKeyboard) = connected()
        guard !devices.isEmpty || !otherKeyboard else { return true }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Turn off Bluetooth?")
        if devices.isEmpty {
            alert.informativeText = L("Your Bluetooth keyboard and mouse will disconnect, and can't be used until Bluetooth is on again.")
        } else {
            // One plain sentence with their names, keyboards and mice first: "Magic Keyboard and MX Master 2S
            // will disconnect, …". More than three: the first two and how many more.
            var names = devices.sorted { $0.kind < $1.kind }.map(\.name)
            if names.count > 3 { names = Array(names.prefix(2)) + [L("%d more", names.count - 2)] }
            alert.informativeText = L("%@ will disconnect, and can't be used until Bluetooth is on again.",
                                      ListFormatter.localizedString(byJoining: names))
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Turn Off")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }
}
