import Foundation
import IOBluetooth
import Observation
import os

/// The equalizer inside Sony headphones (WH-1000XM5 and others that speak Sony's "MDR v2"), the one
/// Sony's app sets: Clear Bass and five bands, done in the headphones, so it adds no delay.
///
/// Sony doesn't publish it. The protocol here is the one Gadgetbridge uses (SonyHeadphonesSupport,
/// Message, SonyProtocolImplV2), checked against mos9527/SonyHeadphonesClient: an RFCOMM channel, frames
/// `3E <type> <seq> <len u32 BE> <payload> <sum> 3C` with 3C/3D/3E escaped as `3D (b & EF)`. Every
/// command (type 0C) is acknowledged (type 01, seq 1 − theirs), one at a time, after an init (`00 00`).
/// Only three payloads ever go out, checked by `isSafePayload`: init, read EQ (`56 00`) and set the
/// manual curve (`58 00 A0 06` + six values, dB + 10). The same channel can reset or power off the
/// headphones, so nothing else is sent.
@MainActor @Observable
final class SonyHeadset: NSObject, IOBluetoothRFCOMMChannelDelegate {
    enum State: Equatable { case absent, connecting, ready }

    nonisolated static let serviceV2 = "956C7B26-D49A-4BA8-B03F-B17D393CB6E2"
    /// Clear Bass (a low shelf; Sony gives no frequency, 60 Hz is where it's shown and where presets read
    /// it), then 400 Hz, 1k, 2.5k, 6.3k, 16k (the order the headphones use).
    nonisolated static let points = [60, 400, 1000, 2500, 6300, 16000]

    nonisolated static var serviceUUID: IOBluetoothSDPUUID {
        var u = UUID(uuidString: serviceV2)!.uuid
        return withUnsafeBytes(of: &u) { IOBluetoothSDPUUID(bytes: $0.baseAddress, length: 16) }
    }

    private(set) var state: State = .absent
    /// The output (CoreAudio UID) whose headphones are on the channel.
    private(set) var uid: String?

    /// Where its six points sit, in Hz (Sony's own bands).
    nonisolated static let frequencies: [Double] = [60, 400, 1000, 2500, 6300, 16000]
    let equalizer = Equalizer(key: "sony", labels: ["60", "400", "1k", "2.5k", "6.3k", "16k"], step: 1,
                              presets: SonyHeadset.presets)

    /// The classic presets read at Sony's points, whole dB.
    nonisolated static let presets: [(name: String, gains: [Double])] = GameHub.classicPresets.map { p in
        (p.name, GameHub.resample(p.gains, from: GameHub.eqFrequencies, to: points).map { $0.rounded() })
    }

    @ObservationIgnored private var channel: IOBluetoothRFCOMMChannel?
    /// `--sony-probe`: every step, for checking the channel on real headphones.
    @ObservationIgnored var trace: ((String) -> Void)?
    @ObservationIgnored private var buffer: [UInt8] = []
    @ObservationIgnored private var seq: UInt8 = 0
    @ObservationIgnored private var queue: [[UInt8]] = []
    @ObservationIgnored private var waiting = false
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var attempt = 0   // bumped per connection, so stale timers are ignored

    override init() {
        super.init()
        equalizer.send = { [weak self] gains in self?.send(curve: gains) }
    }

    /// Does this output have Sony's EQ channel? (Paired Bluetooth headphones offering the MDR v2 service.)
    func supports(_ uid: String) -> Bool {
        if isDemo { return uid == demoUID }
        guard let address = AppModel.bluetoothAddress(uid),
              let device = IOBluetoothDevice(addressString: address), device.isPaired() else { return false }
        return device.getServiceRecord(for: Self.serviceUUID) != nil
    }

    /// Follows what's connected: opens the channel to the first Sony output there, closes it when it goes.
    func follow(connected: Set<String>) {
        if isDemo { return }
        if let uid, connected.contains(uid) { return }
        if uid != nil { close() }
        guard let next = connected.sorted().first(where: { AppModel.bluetoothAddress($0) != nil && supports($0) }) else { return }
        open(next)
    }

    private func open(_ uid: String) {
        trace?("open \(uid)")
        guard let address = AppModel.bluetoothAddress(uid), let device = IOBluetoothDevice(addressString: address),
              let record = device.getServiceRecord(for: Self.serviceUUID) else { return }
        var id: BluetoothRFCOMMChannelID = 0
        guard record.getRFCOMMChannelID(&id) == kIOReturnSuccess else { return }
        self.uid = uid
        state = .connecting
        attempt += 1
        var ch: IOBluetoothRFCOMMChannel?
        let result = device.openRFCOMMChannelAsync(&ch, withChannelID: id, delegate: self)
        if result != kIOReturnSuccess {
            log.error("Sony channel failed: \(result)")
            reset()
        } else {
            channel = ch
        }
    }

    private func close() {
        channel?.close()
        reset()
    }

    private func reset() {
        channel = nil
        uid = nil
        state = .absent
        buffer = []; queue = []; waiting = false; initialized = false; seq = 0
    }

    // MARK: Channel

    nonisolated func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            guard error == kIOReturnSuccess else {
                log.error("Sony channel didn't open: \(error)")
                return reset()
            }
            channel = rfcommChannel
            log.info("Sony channel open")
            // "Connecting too fast fails": a short pause, then init, tried up to three times.
            let mine = attempt
            for (i, delay) in [0.5, 1.75, 3.0].enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.attempt == mine, !self.initialized, self.channel != nil else { return }
                    if i > 0 { self.waiting = false; self.queue.removeAll { $0 == [0x00, 0x00] } }
                    self.enqueue([0x00, 0x00])
                }
            }
        }
    }

    nonisolated func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        MainActor.assumeIsolated {
            guard rfcommChannel === channel else { return }
            log.info("Sony channel closed")
            reset()
        }
    }

    nonisolated func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        let bytes = [UInt8](UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        MainActor.assumeIsolated { receive(bytes) }
    }

    private func receive(_ bytes: [UInt8]) {
        trace?("← " + bytes.map { String(format: "%02X", $0) }.joined(separator: " "))
        buffer += bytes
        while let start = buffer.firstIndex(of: 0x3E), let end = buffer[start...].firstIndex(of: 0x3C) {
            let frame = Array(buffer[(start + 1)..<end])
            buffer.removeSubrange(..<(end + 1))
            if let message = Self.decode(frame) { handle(message) }
        }
        if buffer.count > 4096 { buffer = [] }
    }

    private func handle(_ m: (type: UInt8, seq: UInt8, payload: [UInt8])) {
        if m.type == 0x01 {   // ACK: our command arrived; the next goes out with their seq
            seq = m.seq
            waiting = false
            return pump()
        }
        guard m.type == 0x0C || m.type == 0x0E else { return }
        write(Self.frame(type: 0x01, seq: 1 &- m.seq, payload: []))
        guard let code = m.payload.first else { return }
        if code == 0x01, !initialized {   // protocol info: ready
            initialized = true
            state = .ready
            log.info("Sony ready")
            // Ours if Decibel has a curve for it; otherwise show what the headphones have.
            if equalizer.eq != nil { equalizer.resend() } else { enqueue([0x56, 0x00]) }
        } else if (code == 0x57 || code == 0x59), let gains = Self.curve(m.payload) {
            equalizer.adopt(gains)   // read back, or changed on the phone
        }
    }

    private func send(curve gains: [Double]) {
        guard initialized else { return }
        queue.removeAll { $0.first == 0x58 }   // only the latest curve matters
        enqueue(Self.setCurve(gains))
    }

    private func enqueue(_ payload: [UInt8]) {
        guard Self.isSafePayload(payload) else { return log.error("Sony payload refused") }
        queue.append(payload)
        pump()
    }

    private func pump() {
        guard !waiting, channel != nil, !queue.isEmpty else { return }
        let payload = queue.removeFirst()
        waiting = true
        write(Self.frame(type: 0x0C, seq: seq, payload: payload))
        // No ACK in a second and a half: carry on rather than stall.
        let mine = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.attempt == mine, self.waiting else { return }
            self.waiting = false
            self.pump()
        }
    }

    private func write(_ bytes: [UInt8]) {
        guard let channel else { return }
        trace?("→ " + bytes.map { String(format: "%02X", $0) }.joined(separator: " "))
        var data = bytes
        let result = data.withUnsafeMutableBytes { channel.writeSync($0.baseAddress, length: UInt16($0.count)) }
        if result != kIOReturnSuccess { log.error("Sony write failed: \(result)") }
    }

    // MARK: Protocol

    /// The manual curve: `58 00 A0 06`, then Clear Bass and the five bands, each dB + 10 (0…20).
    nonisolated static func setCurve(_ gains: [Double]) -> [UInt8] {
        [0x58, 0x00, 0xA0, 0x06] + gains.map { UInt8(max(0, min(20, Int($0.rounded()) + 10))) }
    }

    /// Init, read EQ, or a manual curve with six values in range. Nothing else may go out.
    nonisolated static func isSafePayload(_ p: [UInt8]) -> Bool {
        if p == [0x00, 0x00] || p == [0x56, 0x00] { return true }
        return p.count == 10 && Array(p.prefix(4)) == [0x58, 0x00, 0xA0, 0x06] && p.dropFirst(4).allSatisfy { $0 <= 20 }
    }

    /// `57|59 00 <preset> 06 <six values>` → dB, whatever preset the headphones are on.
    nonisolated static func curve(_ p: [UInt8]) -> [Double]? {
        guard p.count == 10, p[3] == 0x06 else { return nil }
        return p[4...].map { Double(Int($0) - 10) }
    }

    nonisolated static func frame(type: UInt8, seq: UInt8, payload: [UInt8]) -> [UInt8] {
        let n = UInt32(payload.count)
        var body: [UInt8] = [type, seq, UInt8(n >> 24), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)] + payload
        body.append(body.reduce(0, &+))
        var out: [UInt8] = [0x3E]
        for b in body {
            if b == 0x3C || b == 0x3D || b == 0x3E { out += [0x3D, b & 0xEF] } else { out.append(b) }
        }
        return out + [0x3C]
    }

    /// The inside of a frame (between 3E and 3C) → type, seq and payload, if the length and sum check out.
    nonisolated static func decode(_ escaped: [UInt8]) -> (type: UInt8, seq: UInt8, payload: [UInt8])? {
        var body: [UInt8] = []
        var escape = false
        for b in escaped {
            if escape { body.append(b | 0x10); escape = false } else if b == 0x3D { escape = true } else { body.append(b) }
        }
        guard body.count >= 7 else { return nil }
        let n = Int(body[2]) << 24 | Int(body[3]) << 16 | Int(body[4]) << 8 | Int(body[5])
        guard body.count == 7 + n, body.dropLast().reduce(0, &+) == body.last else { return nil }
        return (body[0], body[1], Array(body[6..<(6 + n)]))
    }

    // MARK: Demo

    @ObservationIgnored private var isDemo = false
    @ObservationIgnored private var demoUID = ""

    /// Connected headphones with a curve, for `--snapshot --page sony`.
    func applyDemo(uid: String) {
        isDemo = true
        demoUID = uid
        self.uid = uid
        state = .ready
        equalizer.show([3, -1, 2, 3, 0, 1])
    }
}
