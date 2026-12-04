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
