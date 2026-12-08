import Foundation
import IOBluetooth

/// Clicking a paired Bluetooth device that isn't connected connects it, then plays through it,
/// like picking it in Control Center.
extension AppModel {
    /// macOS names a Bluetooth output after its address: "80-99-E7-1C-41-62:output".
    nonisolated static func bluetoothAddress(_ uid: String) -> String? {
        let part = uid.split(separator: ":").first.map(String.init) ?? uid
        let bytes = part.split(separator: "-", omittingEmptySubsequences: false)
        guard bytes.count == 6, bytes.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return bytes.joined(separator: ":")
    }

    /// The Mac's paired headphones and speakers (Bluetooth's audio class), named as macOS names their
    /// outputs: "80-99-E7-1C-41-62:output".
    nonisolated static func pairedBluetoothAudio() -> [OutputDevice] {
        let devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return devices.compactMap { d in
            guard d.deviceClassMajor == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorAudio),
                  let address = d.addressString, !address.isEmpty else { return nil }
            let uid = address.uppercased().replacingOccurrences(of: ":", with: "-") + ":output"
            return OutputDevice(id: 0, uid: uid, name: d.name ?? address, transport: .bluetooth)
        }
    }

    /// Paired, not connected, and Bluetooth: a click can connect it.
    func canConnect(_ uid: String) -> Bool {
        guard !isSnapshot, !connectedUIDs.contains(uid), profiles[uid]?.transport == .bluetooth,
              let address = Self.bluetoothAddress(uid),
              let device = IOBluetoothDevice(addressString: address) else { return false }
        return device.isPaired()
    }

    /// The Bluetooth device playing now: a click disconnects it (macOS then plays through another).
    func canDisconnect(_ uid: String) -> Bool {
        guard !isSnapshot, uid == device?.uid, profiles[uid]?.transport == .bluetooth,
              let address = Self.bluetoothAddress(uid),
              let device = IOBluetoothDevice(addressString: address) else { return false }
        return device.isConnected()
    }

    func disconnectBluetooth(_ uid: String) {
        guard let address = Self.bluetoothAddress(uid) else { return }
        Task.detached { _ = IOBluetoothDevice(addressString: address)?.closeConnection() }
    }

    /// Starts connecting; clicking the same device again while it's trying stops, and another device
    /// takes over from it.
    func connectBluetooth(_ uid: String) {
        if bluetoothConnecting == uid { return cancelBluetoothConnect() }
        if bluetoothConnecting != nil { cancelBluetoothConnect() }
        guard let address = Self.bluetoothAddress(uid), let device = IOBluetoothDevice(addressString: address) else { return }
        bluetoothAttempt += 1
        let attempt = bluetoothAttempt
        bluetoothConnecting = uid
        bluetoothFailed = nil
        let connector = BluetoothConnector(device: device) { [weak self] ok in
            guard let self, self.bluetoothAttempt == attempt else { return }
            self.bluetoothConnector = nil
            self.connected(uid, ok: ok, attempt: attempt)
        }
        bluetoothConnector = connector
        if !connector.start() { bluetoothConnector = nil; failed(uid) }
    }

    /// Gives up on the connection being made, at once (macOS stops paging the device).
    func cancelBluetoothConnect() {
        guard bluetoothConnecting != nil else { return }
        bluetoothAttempt += 1
        bluetoothConnector?.cancel()
        bluetoothConnector = nil
        bluetoothConnecting = nil
    }

    private func connected(_ uid: String, ok: Bool, attempt: Int) {
        guard ok else { return failed(uid) }
        // The audio device turns up a moment after the link does.
        Task {
            for _ in 0..<40 {
                guard bluetoothAttempt == attempt else { return }
                refreshConnected()
                if connectedUIDs.contains(uid) {
                    useOutput(uid)
                    bluetoothConnecting = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            if bluetoothAttempt == attempt { failed(uid) }
        }
    }

    private func failed(_ uid: String) {
        bluetoothConnecting = nil
        bluetoothFailed = uid
        Task {
            try? await Task.sleep(for: .seconds(3))
            if bluetoothFailed == uid { bluetoothFailed = nil }
        }
    }
}

/// Opens a Bluetooth link without blocking, so it can be stopped half way (IOBluetooth answers on the main
/// run loop).
final class BluetoothConnector: NSObject {
    private let device: IOBluetoothDevice
    private let done: @MainActor (Bool) -> Void
    private var finished = false

    init(device: IOBluetoothDevice, done: @escaping @MainActor (Bool) -> Void) {
        self.device = device
        self.done = done
    }

    @MainActor func start() -> Bool {
        device.openConnection(self) == kIOReturnSuccess
    }

    @MainActor func cancel() {
        finished = true
        device.closeConnection()
    }

    @objc func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        MainActor.assumeIsolated {
            guard !finished else { return }
            finished = true
            done(status == kIOReturnSuccess)
        }
    }
}
