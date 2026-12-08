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

    func connectBluetooth(_ uid: String) {
        guard bluetoothConnecting == nil, let address = Self.bluetoothAddress(uid) else { return }
        bluetoothConnecting = uid
        bluetoothFailed = nil
        Task.detached {
            // Blocks until the headphones answer or give up (a few seconds when they're off or away).
            let result = IOBluetoothDevice(addressString: address)?.openConnection() ?? kIOReturnNotFound
            await MainActor.run { self.connected(uid, ok: result == kIOReturnSuccess) }
        }
    }

    private func connected(_ uid: String, ok: Bool) {
        guard ok else { return failed(uid) }
        // The audio device turns up a moment after the link does.
        Task {
            for _ in 0..<40 {
                refreshConnected()
                if connectedUIDs.contains(uid) {
                    useOutput(uid)
                    bluetoothConnecting = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            failed(uid)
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
