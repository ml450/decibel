import AppKit
import IOBluetooth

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
    /// a desktop Mac that can leave no way to switch it back on.
    static var connectedInputDevices: [String] {
        let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        return paired
            .filter { $0.isConnected() && $0.deviceClassMajor == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorPeripheral) }
            .map { $0.name ?? L("A Bluetooth device") }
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
