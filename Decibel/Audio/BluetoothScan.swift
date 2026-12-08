import Foundation
import IOBluetooth

/// Headphones and speakers in pairing mode near the Mac, found by the Devices card's scan button.
struct NearbyDevice: Equatable, Identifiable {
    let uid: String
    var name: String
    var id: String { uid }

    var output: OutputDevice { OutputDevice(id: 0, uid: uid, name: name, transport: .bluetooth) }
}

extension AppModel {
    /// Looks for nearby Bluetooth audio devices for a few seconds; they're listed under Devices. Pressed again
    /// while it looks, it stops (what it found so far stays listed).
    func scanBluetooth() {
        guard !isSnapshot else { return }
        if bluetoothScanning {
            bluetoothScanner?.stop()
            bluetoothScanner = nil
            bluetoothScanning = false
            return
        }
        // Bluetooth off: turn it on first (the switch on the device tile lights with it), then look once
        // the radio is up. Looking with it off would find nothing.
        if !BluetoothPower.isOn {
            guard BluetoothPower.set(true) else { BluetoothPower.openSettings(); return }
            bluetoothScanning = true
            Task { @MainActor [weak self] in
                for _ in 0..<40 where !BluetoothPower.isOn { try? await Task.sleep(for: .milliseconds(100)) }
                guard let self, self.bluetoothScanning, self.bluetoothScanner == nil else { return }
                self.bluetoothScanning = false
                if BluetoothPower.isOn { self.scanBluetooth() }
            }
            return
        }
        let scanner = BluetoothScanner { [weak self] found in
            guard let self else { return }
            let known = Set(self.profiles.keys).union(self.hiddenNearby)
            let fresh = found.filter { !known.contains($0.uid) }
            if fresh != self.nearbyBluetooth { self.nearbyBluetooth = fresh }
        } done: { [weak self] in
            self?.bluetoothScanning = false
            self?.bluetoothScanner = nil
        }
        bluetoothScanner = scanner
        if scanner.start() { bluetoothScanning = true } else { bluetoothScanner = nil }
    }

    /// Swiped away: off the list; hidden ones stay off it in later scans too.
    func dismissNearby(_ nearby: NearbyDevice, forever: Bool) {
        nearbyBluetooth.removeAll { $0.uid == nearby.uid }
        if forever { hiddenNearby.insert(nearby.uid) }
    }

    /// A nearby device clicked: pair with it, then connect and play through it. Clicking it again while
    /// that's going on stops.
    func pairBluetooth(_ nearby: NearbyDevice) {
        if bluetoothConnecting == nearby.uid {
            bluetoothPairer?.cancel()
            bluetoothPairer = nil
            bluetoothConnecting = nil
            return
        }
        if bluetoothConnecting != nil { cancelBluetoothConnect() }
        guard let address = Self.bluetoothAddress(nearby.uid),
              let device = IOBluetoothDevice(addressString: address) else { return }
        bluetoothScanner?.stop()   // an inquiry running slows pairing down
        bluetoothConnecting = nearby.uid
        let pairer = BluetoothPairer(device: device) { [weak self] ok in
            guard let self, self.bluetoothConnecting == nearby.uid else { return }
            self.bluetoothPairer = nil
            self.bluetoothConnecting = nil
            guard ok else { return }
            self.nearbyBluetooth.removeAll { $0.uid == nearby.uid }
            self.loadPairedBluetooth()
            self.connectBluetooth(nearby.uid)
        }
        bluetoothPairer = pairer
        if !pairer.start() { bluetoothPairer = nil; bluetoothConnecting = nil }
    }
}

/// A device inquiry: reports the audio devices found as it goes (names arrive a little after the devices).
final class BluetoothScanner: NSObject, IOBluetoothDeviceInquiryDelegate {
    private var inquiry: IOBluetoothDeviceInquiry?
    private var found: [String: NearbyDevice] = [:]
    private var order: [String] = []
    private let update: @MainActor ([NearbyDevice]) -> Void
    private let done: @MainActor () -> Void

    init(update: @escaping @MainActor ([NearbyDevice]) -> Void, done: @escaping @MainActor () -> Void) {
        self.update = update
        self.done = done
    }

    @MainActor func start() -> Bool {
        guard let inquiry = IOBluetoothDeviceInquiry(delegate: self) else { return false }
        inquiry.inquiryLength = 8
        inquiry.updateNewDeviceNames = true
        inquiry.setSearchCriteria(BluetoothServiceClassMajor(kBluetoothServiceClassMajorAny),
                                  majorDeviceClass: BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorAudio),
                                  minorDeviceClass: BluetoothDeviceClassMinor(kBluetoothDeviceClassMinorAny))
        self.inquiry = inquiry
        return inquiry.start() == kIOReturnSuccess
    }

    @MainActor func stop() {
        inquiry?.stop()
    }

    private func note(_ device: IOBluetoothDevice) {
        guard device.deviceClassMajor == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorAudio),
              !device.isPaired(), let address = device.addressString, !address.isEmpty else { return }
        let uid = address.uppercased().replacingOccurrences(of: ":", with: "-") + ":output"
        // Without a name yet it waits: a row of bare addresses means nothing to anyone.
        guard let name = device.name, !name.isEmpty else { return }
        if found[uid] == nil { order.append(uid) }
        found[uid] = NearbyDevice(uid: uid, name: name)
        let list = order.compactMap { found[$0] }
        MainActor.assumeIsolated { update(list) }
    }

    func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!) {
        if let device { note(device) }
    }

    func deviceInquiryDeviceNameUpdated(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!, devicesRemaining: UInt32) {
        if let device { note(device) }
    }

    func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        MainActor.assumeIsolated { done() }
    }
}

/// Pairs with a device, saying yes to the "do these numbers match" question headphones ask (they have no
/// screen to show one on).
final class BluetoothPairer: NSObject {
    private let pair: IOBluetoothDevicePair?
    private let done: @MainActor (Bool) -> Void
    private var finished = false

    init(device: IOBluetoothDevice, done: @escaping @MainActor (Bool) -> Void) {
        pair = IOBluetoothDevicePair(device: device)
        self.done = done
        super.init()
        pair?.delegate = self
    }

    @MainActor func start() -> Bool {
        pair?.start() == kIOReturnSuccess
    }

    @MainActor func cancel() {
        finished = true
        pair?.stop()
    }

    @objc func devicePairingUserConfirmationRequest(_ sender: Any!, numericValue: BluetoothNumericValue) {
        pair?.replyUserConfirmation(true)
    }

    @objc func devicePairingPINCodeRequest(_ sender: Any!) {
        // Headphones and speakers that still use PINs nearly all take 0000.
        var pin = BluetoothPINCode()
        withUnsafeMutableBytes(of: &pin) { bytes in for (i, c) in "0000".utf8.enumerated() { bytes[i] = c } }
        pair?.replyPINCode(4, pinCode: &pin)
    }

    @objc func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        MainActor.assumeIsolated {
            guard !finished else { return }
            finished = true
            done(error == kIOReturnSuccess)
        }
    }
}
