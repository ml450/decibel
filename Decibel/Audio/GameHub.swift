import AppKit
import IOKit.hid

/// The SteelSeries GameHub, the base station of the Arctis Nova Pro Omni.
///
/// Its USB audio has no volume macOS can change (the Sound menu greys the slider out), so the level is set
/// on the box itself, over a vendor HID interface that needs no permission:
/// - `06 25 nn` sets the attenuation to nn dB (0 = loudest, 56 = quietest),
/// - `07 25 nn` arrives when someone turns the wheel on the box or the headset,
/// - `06 b0` asks for status; any answer means the box is awake and listening.
/// The box never says which level it's at and doesn't confirm a change, so Decibel keeps the level itself
/// and sends it again whenever the box appears, the Mac wakes, or the box answers again after a silence.
@Observable @MainActor
final class GameHub {
    static let vendorID = 0x1038
    static let productID = 0x2290
    static let maxAttenuation = 56

    enum State: Equatable {
        case absent, checking, ready, notResponding
    }

    private(set) var state: State = .absent
    /// dB below maximum (0…56). nil until Decibel has set it or heard the wheel, since the box can't be asked.
    private(set) var attenuation: Int? = UserDefaults.standard.object(forKey: "gameHubAttenuation") as? Int
    /// ArctisVolum (the helper Decibel replaces) is running; leave start-up and the keys to it.
    private(set) var otherControllerRunning = false
    /// The box has been seen on this Mac at some point (shows its settings even while it's unplugged).
    private(set) var everSeen = UserDefaults.standard.bool(forKey: "gameHubSeen")

    /// Called after the level, the state or the connection changes.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Every report from the box, for `--gamehub`.
    @ObservationIgnored var onReport: (([UInt8]) -> Void)?
    /// Off for `--gamehub`, which only listens.
    @ObservationIgnored var sendsLevel = true

    @ObservationIgnored private var manager: IOHIDManager?
    @ObservationIgnored private var device: IOHIDDevice?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    @ObservationIgnored private var waitingForStatus = 0   // bumped per request, so stale timeouts are ignored
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var wakeObserver: Any?

    /// The Omni's audio device (USB, no system volume) while the box is around.
    func drives(_ output: OutputDevice) -> Bool {
        state != .absent && Self.isGameHubAudio(name: output.name, transport: output.transport)
    }

    /// macOS's sixteen volume steps on the box's 56 dB (3.5 dB apart, on whole dB): 0, 4, 7, 11 … 53, 56.
    /// One key press is one step, so the bubble's bar moves one whole segment.
    nonisolated static let steps: [Int] = (0...16).map { Int((Double($0) * 56 / 16).rounded()) }

    /// The next step louder or quieter; from a level between steps (the wheel, fine steps), the nearest one that way.
    nonisolated static func step(from level: Int, louder: Bool) -> Int {
        louder ? steps.last { $0 < level } ?? 0 : steps.first { $0 > level } ?? 56
    }

    nonisolated static func isGameHubAudio(name: String, transport: Transport) -> Bool {
        transport == .usb && name.lowercased().contains("arctis")
    }

    func volumeInfo(muted: Bool) -> VolumeInfo {
        let db = Double(attenuation ?? 0)
        return VolumeInfo(scalar: 1 - db / Double(Self.maxAttenuation), decibels: -db, muted: muted,
                          hasControl: true, source: .hardware)
    }

    /// A connected box at −20 dB, for `--snapshot --page gamehub`.
    func applyDemo() {
        state = .ready
        attenuation = 20
        everSeen = true
        eq = [4.5, -2, 3.5, 4, -1.5, 0.5]
    }

    // MARK: Start

    func start() {
        guard manager == nil else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDVendorIDKey: Self.vendorID,
            kIOHIDProductIDKey: Self.productID,
            kIOHIDPrimaryUsagePageKey: 0xFFC0,
            kIOHIDPrimaryUsageKey: 0x01,
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            let hub = Unmanaged<GameHub>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { hub.attach(device) }
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let hub = Unmanaged<GameHub>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { hub.detach(device) }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = manager

        otherControllerRunning = Self.arctisVolumRunning()
        // Every 30 s: is the box still answering, and is ArctisVolum around?
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let other = Self.arctisVolumRunning()
                if other != self.otherControllerRunning { self.otherControllerRunning = other; self.onChange?() }
                if self.device != nil { self.checkStatus(fresh: true) }
            }
        }
        // After sleep the box may have lost its level; send it again once it answers.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard self.device != nil else { return }
                    self.state = .checking
                    self.checkStatus(fresh: true)
                }
            }
        }
    }

    private func attach(_ device: IOHIDDevice) {
        guard self.device == nil else { return }
        self.device = device
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { context, _, _, _, _, report, length in
            guard let context else { return }
            let hub = Unmanaged<GameHub>.fromOpaque(context).takeUnretainedValue()
            let bytes = Array(UnsafeBufferPointer(start: report, count: max(0, length)))
            MainActor.assumeIsolated { hub.received(bytes) }
        }, Unmanaged.passUnretained(self).toOpaque())
        if !everSeen {
            everSeen = true
            UserDefaults.standard.set(true, forKey: "gameHubSeen")
        }
        log.info("GameHub connected")
        state = .checking
        checkStatus(fresh: true)
        onChange?()
    }

    private func detach(_ device: IOHIDDevice) {
        guard self.device === device else { return }
        self.device = nil
        waitingForStatus += 1
        state = .absent
        log.info("GameHub disconnected")
        onChange?()
    }

    // MARK: Level

    /// Sets the level (dB below maximum) and remembers it.
    func set(attenuation value: Int) {
        let value = min(Self.maxAttenuation, max(0, value))
        remember(value)
        send([0x06, 0x25, UInt8(value)])
        onChange?()
    }

    /// The slider: 1 = loudest, 0 = quietest.
    func set(scalar: Double) {
        set(attenuation: Int(((1 - min(1, max(0, scalar))) * Double(Self.maxAttenuation)).rounded()))
    }

    private func remember(_ value: Int) {
        attenuation = value
        UserDefaults.standard.set(value, forKey: "gameHubAttenuation")
    }

    /// Sends the remembered level (after start-up, wake or a reconnect). ArctisVolum does this itself.
    private func push() {
        guard let attenuation, sendsLevel, !otherControllerRunning else { return }
        send([0x06, 0x25, UInt8(attenuation)])
        log.info("GameHub level sent again: −\(attenuation) dB")
    }

    // MARK: Equalizer

    /// The box's own ten-band EQ on what it sends the headset (2.4 GHz), so it adds no delay: Decibel only
    /// writes the curve, the box does the filtering. Written to the box's Custom slot as one 1036-byte
    /// feature report, `01 1b 04 <short name 6> <name 61> <10 × band>`, each band
    /// `<Hz u16 LE> <type 1 = peak> <gain int8, tenths of a dB> <Q × 1000 u16 LE>`. That layout was confirmed
    /// by ear on an Omni (omarchy-arctis-headset, Hushdeck, Cisien/arctis-things). The box doesn't answer
    /// or confirm, and may forget it when unplugged, so Decibel sends it again whenever the box answers.
    nonisolated static let eqFrequencies = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    nonisolated static let eqRange: ClosedRange<Double> = -10...10
    nonisolated static let eqReportLength = 1036
    /// The six points you drag, like Spotify's; the box's ten bands follow the line between them.
    nonisolated static let eqPoints = [60, 150, 400, 1000, 2400, 15000]

    /// Reads a curve through `points` at `frequencies`: straight between neighbours on a log scale,
    /// level past the ends, half-dB steps.
    nonisolated static func resample(_ gains: [Double], from points: [Int], to frequencies: [Int]) -> [Double] {
        guard gains.count == points.count, let first = gains.first, let last = gains.last else { return [] }
        let xs = points.map { log2(Double($0)) }
        return frequencies.map { f in
            let x = log2(Double(f))
            guard x > xs[0] else { return first }
            guard let j = xs.firstIndex(where: { $0 >= x }) else { return last }
            let t = (x - xs[j - 1]) / (xs[j] - xs[j - 1])
            return ((gains[j - 1] + (gains[j] - gains[j - 1]) * t) * 2).rounded() / 2
        }
    }

    /// The ten bands the box gets for six points.
    nonisolated static func bands(_ points: [Double]) -> [Double] { resample(points, from: eqPoints, to: eqFrequencies) }

    /// Curves kept from when there were ten points, read at the six.
    nonisolated static func sixPoints(_ gains: [Double]?) -> [Double]? {
        guard let gains else { return nil }
        if gains.count == eqFrequencies.count { return resample(gains, from: eqFrequencies, to: eqPoints) }
        return gains.count == eqPoints.count ? gains : nil
    }

    /// dB per band, half-dB steps; nil until set here (the box keeps whatever it had).
    private(set) var eq: [Double]? = GameHub.sixPoints(UserDefaults.standard.array(forKey: "gameHubEQ") as? [Double])
    @ObservationIgnored private var eqWork: DispatchWorkItem?
    /// The preset picked, by name; nil is Manual, your own curve.
    private(set) var eqPreset: String? = UserDefaults.standard.string(forKey: "gameHubEQPreset")
    /// Your own curve, kept while a preset is on so Manual brings it back.
    private(set) var eqManual: [Double]? = GameHub.sixPoints(UserDefaults.standard.array(forKey: "gameHubEQManual") as? [Double])

    /// The classic presets, read at the six points.
    nonisolated static let eqPresets: [(name: String, gains: [Double])] =
        classicPresets.map { ($0.name, sixPoints($0.gains) ?? []) }

    /// The classic ten-band presets (32 Hz … 16 kHz, the same bands as the box), rounded to half a dB.
    private nonisolated static let classicPresets: [(name: String, gains: [Double])] = [
        ("Flat", [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ("Acoustic", [5, 5, 4, 1, 2, 1.5, 3.5, 4, 3.5, 2]),
        ("Bass booster", [5.5, 4.5, 3.5, 2.5, 1.5, 0, 0, 0, 0, 0]),
        ("Bass reducer", [-5.5, -4.5, -3.5, -2.5, -1.5, 0, 0, 0, 0, 0]),
        ("Classical", [4.5, 3.5, 3, 2.5, -1.5, -1.5, 0, 2, 3, 3.5]),
        ("Dance", [3.5, 6.5, 5, 0, 2, 3.5, 5, 4.5, 3.5, 0]),
        ("Deep", [5, 3.5, 1.5, 1, 3, 2.5, 1.5, -2, -3.5, -4.5]),
        ("Electronic", [4, 4, 1, 0, -2, 2, 1, 1, 4, 5]),
        ("Hip-hop", [5, 4, 1.5, 3, -1, -1, 1.5, -1, 2, 3]),
        ("Jazz", [4, 3, 1.5, 2, -1.5, -1.5, 0, 1.5, 3, 3.5]),
        ("Latin", [4.5, 3, 0, 0, -1.5, -1.5, -1.5, 0, 3, 4.5]),
        ("Loudness", [6, 4, 0, 0, -2, 0, -1, -5, 5, 1]),
        ("Lounge", [-3, -1.5, -0.5, 1.5, 4, 2.5, 0, -1.5, 2, 1]),
        ("Piano", [3, 2, 0, 2.5, 3, 1.5, 3.5, 4.5, 3, 3.5]),
        ("Pop", [-1.5, -1, 0, 2, 4, 4, 2, 0, -1, -1.5]),
        ("R&B", [2.5, 7, 5.5, 1.5, -2, -1.5, 2.5, 2.5, 3, 3.5]),
        ("Rock", [5, 4, 3, 1.5, -0.5, -1, 0.5, 2.5, 3.5, 4.5]),
        ("Small speakers", [5.5, 4.5, 3.5, 2.5, 1.5, 0, -1.5, -2.5, -3.5, -4.5]),
        ("Spoken word", [-3.5, -0.5, 0, 0.5, 3.5, 4.5, 5, 4.5, 2.5, 0]),
        ("Treble booster", [0, 0, 0, 0, 0, 1.5, 2.5, 3.5, 4.5, 5.5]),
        ("Treble reducer", [0, 0, 0, 0, 0, -1.5, -2.5, -3.5, -4.5, -5.5]),
        ("Vocal booster", [-1.5, -3, -3, 1.5, 3.5, 3.5, 3, 1.5, 0, -1.5]),
    ]

    /// Curves you saved, by name, in the order saved.
    private(set) var eqSaved: [(name: String, gains: [Double])] = GameHub.loadSaved()

    private static func loadSaved() -> [(name: String, gains: [Double])] {
        let list = UserDefaults.standard.array(forKey: "gameHubEQSaved") as? [[String: Any]] ?? []
        return list.compactMap { d in
            guard let name = d["name"] as? String, let gains = sixPoints(d["gains"] as? [Double]) else { return nil }
            return (name, gains)
        }
    }

    private func storeSaved() {
        UserDefaults.standard.set(eqSaved.map { ["name": $0.name, "gains": $0.gains] as [String: Any] }, forKey: "gameHubEQSaved")
    }

    /// Saves what's playing under a name (replacing one of that name) and picks it.
    func saveEQPreset(named raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let eq else { return }
        if let i = eqSaved.firstIndex(where: { $0.name == name }) { eqSaved[i].gains = eq } else { eqSaved.append((name, eq)) }
        storeSaved()
        eqPreset = name
        UserDefaults.standard.set(name, forKey: "gameHubEQPreset")
    }

    /// Forgets a saved curve; if it was on, back to Manual.
    func deleteEQPreset(named name: String) {
        eqSaved.removeAll { $0.name == name }
        storeSaved()
        if eqPreset == name { choose(eqPreset: nil) }
    }

    func isSaved(_ name: String) -> Bool { eqSaved.contains { $0.name == name } }

    /// Picks a preset (saved or built in), or Manual (nil): your own curve as you left it.
    func choose(eqPreset name: String?) {
        eqPreset = name
        UserDefaults.standard.set(name, forKey: "gameHubEQPreset")
        let flat = [Double](repeating: 0, count: Self.eqPoints.count)
        let gains = name.flatMap { n in (eqSaved + Self.eqPresets).first { $0.name == n }?.gains } ?? eqManual ?? flat
        set(eq: gains)
    }

    /// Your own curve: a drag starts from what's playing, so moving one point of a preset keeps the rest.
    func setManual(eq gains: [Double]) {
        if eqPreset != nil {
            eqPreset = nil
            UserDefaults.standard.removeObject(forKey: "gameHubEQPreset")
        }
        eqManual = gains
        UserDefaults.standard.set(gains, forKey: "gameHubEQManual")
        set(eq: gains)
    }

    /// Remembers the curve and sends it a moment after the last change, so a drag is one write, not dozens.
    func set(eq gains: [Double]) {
        let gains = gains.map { min(Self.eqRange.upperBound, max(Self.eqRange.lowerBound, ($0 * 2).rounded() / 2)) }
        guard gains.count == Self.eqPoints.count else { return }
        eq = gains
        UserDefaults.standard.set(gains, forKey: "gameHubEQ")
        eqWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.pushEQ() }
        eqWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// The feature report for a curve, or nil if it isn't one Decibel may send.
    nonisolated static func eqReport(_ gains: [Double]) -> [UInt8]? {
        guard gains.count == eqFrequencies.count, gains.allSatisfy(eqRange.contains) else { return nil }
        func text(_ s: String, _ n: Int) -> [UInt8] { Array(s.utf8.prefix(n)) + [UInt8](repeating: 0, count: max(0, n - s.utf8.count)) }
        var r: [UInt8] = [0x01, 0x1B, 0x04] + text("Decibl", 6) + text("Decibel", 61)
        for (hz, db) in zip(eqFrequencies, gains) {
            let tenths = Int8((db * 10).rounded()), q: UInt16 = 1414
            r += [UInt8(hz & 0xFF), UInt8(hz >> 8), 0x01, UInt8(bitPattern: tenths), UInt8(q & 0xFF), UInt8(q >> 8)]
        }
        r += [UInt8](repeating: 0, count: eqReportLength - r.count)
        return isSafeEQReport(r) ? r : nil
    }

    /// The last check before bytes leave: the same feature report channel carries firmware updates, so
    /// only this exact shape goes out (the EQ opcode, the Custom slot, ten sane bands, the right length).
    nonisolated static func isSafeEQReport(_ r: [UInt8]) -> Bool {
        guard r.count == eqReportLength, r[0] == 0x01, r[1] == 0x1B, r[2] == 0x04 else { return false }
        for i in 0..<eqFrequencies.count {
            let b = 3 + 6 + 61 + i * 6
            let hz = Int(r[b]) | Int(r[b + 1]) << 8, gain = Int(Int8(bitPattern: r[b + 3]))
            let q = Int(r[b + 4]) | Int(r[b + 5]) << 8
            guard hz == eqFrequencies[i], r[b + 2] == 0x01, (-100...100).contains(gain), q == 1414 else { return false }
        }
        return r[(3 + 6 + 61 + 60)...].allSatisfy { $0 == 0 }
    }

    private func pushEQ() {
        guard let eq, let device, sendsLevel, let report = Self.eqReport(Self.bands(eq)) else { return }
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0x01, report, report.count)
        if result == kIOReturnSuccess {
            log.info("GameHub EQ sent")
        } else {
            log.error("GameHub EQ failed: \(result)")
        }
    }

    // MARK: Reports

    enum Report: Equatable {
        case wheel(attenuation: Int)
        case status
        case other
    }

    /// Input reports carry their report ID first: `07 25 nn` for the wheel, `.. b0 ..` answering `06 b0`.
    nonisolated static func parse(_ bytes: [UInt8]) -> Report {
        if bytes.count >= 3, bytes[0] == 0x07, bytes[1] == 0x25 { return .wheel(attenuation: Int(bytes[2])) }
        if bytes.count >= 2, bytes[0] == 0x25 { return .wheel(attenuation: Int(bytes[1])) }   // without the ID
        if bytes.prefix(2).contains(0xB0) { return .status }
        return .other
    }

    private func received(_ bytes: [UInt8]) {
        onReport?(bytes)
        switch Self.parse(bytes) {
        case .wheel(let value):
            remember(min(Self.maxAttenuation, value))
            markResponding(push: false)   // the wheel just set it
            onChange?()
        case .status:
            markResponding(push: true)
        case .other:
            break
        }
    }

    private func markResponding(push shouldPush: Bool) {
        waitingForStatus += 1
        attempts = 0
        guard state != .ready else { return }
        state = .ready
        if shouldPush { push() }
        // The curve too, a little after the level (the box wants a pause between commands).
        if eq != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.pushEQ() } }
        onChange?()
    }

    /// Asks for status up to three times, a second apart; no answer means the box isn't listening.
    func checkStatus(fresh: Bool = false) {
        guard device != nil else { return }
        if fresh { attempts = 0 }
        attempts += 1
        waitingForStatus += 1
        let request = waitingForStatus
        send([0x06, 0xB0])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.waitingForStatus == request, self.device != nil else { return }
            if self.attempts < 3 {
                self.checkStatus()
            } else if self.state != .notResponding {
                self.state = .notResponding
                log.info("GameHub isn't answering")
                self.onChange?()
            }
        }
    }

    @discardableResult
    private func send(_ bytes: [UInt8]) -> Bool {
        guard let device, let id = bytes.first else { return false }
        var report = [UInt8](repeating: 0, count: 64)
        report.replaceSubrange(0..<bytes.count, with: bytes)
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(id), report, report.count)
        if result != kIOReturnSuccess { log.error("GameHub report failed: \(result)") }
        return result == kIOReturnSuccess
    }

    // MARK: ArctisVolum

    /// The earlier menu bar helper for the GameHub. Both sending levels at once would fight.
    static func arctisVolumRunning() -> Bool {
        let apps = NSWorkspace.shared.runningApplications.contains { app in
            [app.localizedName, app.bundleIdentifier, app.executableURL?.lastPathComponent]
                .compactMap { $0?.lowercased() }
                .contains { $0.contains("arctisvolum") }
        }
        if apps { return true }
        // It may also run as a plain process (a launch agent).
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(count) + 16)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var name = [CChar](repeating: 0, count: 64)
        for pid in pids.prefix(Int(max(0, n))) where pid > 0 {
            if proc_name(pid, &name, UInt32(name.count)) > 0,
               String(cString: name).lowercased().contains("arctisvolum") { return true }
        }
        return false
    }
}
