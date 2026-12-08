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

    /// What switching Bluetooth off would cut off: every Bluetooth device connected now that isn't for sound
    /// (mice, keyboards, trackpads, controllers…), and whether there is any other keyboard to switch it back
    /// on with (built in, or on a cable or receiver). A sleeping Magic Keyboard isn't connected at that
    /// moment, so a Mac with no other keyboard is always asked about.
    private static func inputs() -> (bluetooth: [String], otherKeyboard: Bool) {
        let audio = Set(OutputDeviceMonitor.outputDevices().map { $0.name.lowercased() })
        var names: [String] = []
        func add(_ name: String) {
            guard !audio.contains(name.lowercased()), !names.contains(name) else { return }
            names.append(name)
        }
        var otherKeyboard = false

        // The input devices themselves: readable without any permission.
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
                let pages = Set(usages.compactMap { $0["DeviceUsagePage"] })
                let keyboard = usages.contains { $0["DeviceUsagePage"] == 1 && [6, 7].contains($0["DeviceUsage"]) }
                let transport = property("Transport") as? String ?? ""
                if transport.localizedCaseInsensitiveContains("Bluetooth") {
                    // Headphones' play/pause and volume buttons (the consumer page alone) are sound, not input.
                    guard !pages.isEmpty, !pages.isSubset(of: [12]) else { continue }
                    add(property("Product") as? String ?? L("A Bluetooth device"))
                } else if keyboard, (property("Built-In") as? Bool) == true
                            || ["USB", "FIFO", "SPI", "I2C"].contains(transport) {
                    otherKeyboard = true
                }
            }
        }
        // Bluetooth's own list too, where it's allowed to answer: all but sound, phones and computers.
        let skip: Set<BluetoothDeviceClassMajor> = [1, 2, 3, 4]
        for device in IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        where device.isConnected() && !skip.contains(device.deviceClassMajor) {
            add(device.name ?? L("A Bluetooth device"))
        }
        return (names, otherKeyboard)
    }

    /// Asks first when switching off could take a mouse, keyboard or trackpad with it. True = go ahead.
    @MainActor
    static func confirmTurningOff() -> Bool {
        let (names, otherKeyboard) = inputs()
        guard !names.isEmpty || !otherKeyboard else { return true }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Turn off Bluetooth?")
        alert.informativeText = otherKeyboard
            ? L("%@ will disconnect, and can't be used until Bluetooth is on again.",
                ListFormatter.localizedString(byJoining: names))
            : L("Your Bluetooth keyboard and mouse will disconnect, and can't be used until Bluetooth is on again.")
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
