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

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }
}
