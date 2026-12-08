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

    /// Connected Bluetooth mice, keyboards and trackpads: switching Bluetooth off cuts them off too, and on
    /// a desktop Mac that can leave no way to switch it back on. Read from the input devices themselves
    /// (no permission needed, unlike asking Bluetooth, which comes back empty without it).
    static var connectedInputDevices: [String] {
        var names: [String] = []
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                // On the device, or failing that on what it hangs from (some keyboards keep it there).
                func property(_ key: String) -> Any? {
                    IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
                }
                guard let transport = property("Transport") as? String,
                      transport.localizedCaseInsensitiveContains("Bluetooth") else { continue }
                var usages = property("DeviceUsagePairs") as? [[String: Int]] ?? []
                if let page = property("PrimaryUsagePage") as? Int, let usage = property("PrimaryUsage") as? Int {
                    usages.append(["DeviceUsagePage": page, "DeviceUsage": usage])
                }
                // Generic desktop pointer, mouse, keyboard or keypad; the keyboard page; or a digitizer (trackpad).
                let isInput = usages.contains { pair in
                    let page = pair["DeviceUsagePage"], usage = pair["DeviceUsage"]
                    return (page == 1 && [1, 2, 6, 7].contains(usage)) || page == 7 || page == 13
                }
                guard isInput else { continue }
                let name = property("Product") as? String ?? L("A Bluetooth device")
                if !names.contains(name) { names.append(name) }
            }
        }
        // Bluetooth's own list too, where it's allowed to answer.
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        for device in paired where device.isConnected()
            && device.deviceClassMajor == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorPeripheral) {
            let name = device.name ?? L("A Bluetooth device")
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// Asks first when switching off would take a mouse, keyboard or trackpad with it. True = go ahead.
    @MainActor
    static func confirmTurningOff() -> Bool {
        let inputs = connectedInputDevices
        guard !inputs.isEmpty else { return true }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Turn off Bluetooth?")
        alert.informativeText = L("%@ will disconnect, and can't be used until Bluetooth is on again.",
                                  ListFormatter.localizedString(byJoining: inputs))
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
