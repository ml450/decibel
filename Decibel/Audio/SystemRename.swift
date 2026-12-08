import CoreAudio
import Foundation
import IOBluetooth

/// Renaming a device in Decibel renames it for the whole Mac where macOS allows it: a Bluetooth device
/// the way System Settings does, and an audio device whose name the system lets be set (aggregate and
/// some virtual ones). A wired USB device keeps the name its maker gave it; Decibel's name still applies.
enum SystemRename {
    static func apply(uid: String, transport: Transport, name: String) {
        guard !name.isEmpty else { return }
        if transport == .bluetooth, let address = AppModel.bluetoothAddress(uid),
           let device = IOBluetoothDevice(addressString: address) {
            let rename = NSSelectorFromString("rename:")
            if device.responds(to: rename) { device.perform(rename, with: name) }
            return
        }
        guard let id = OutputDeviceMonitor.outputDevices().first(where: { $0.uid == uid })?.id, id != 0 else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(id, &address, &settable) == noErr, settable.boolValue else { return }
        var cf = name as CFString
        _ = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<CFString>.size), &cf)
    }
}
