import AppKit
import CoreGraphics
import Observation
import ScreenCaptureKit
import ServiceManagement
import SwiftUI
import UserNotifications
import os

let log = Logger(subsystem: "local.decibel.app", category: "decibel")

enum PanelPage: Equatable {
    case home, loudness, settings, sync, device(String), calibrate, loudnessHistory, loudnessEntry(Int64)
}

enum CaptureState: Equatable {
    /// `waiting`: the tap is off because nothing is playing (so macOS shows no recording indicator).
    case starting, needsPermission, running, waiting, failed(String)

    var isHealthy: Bool { self == .running || self == .waiting }
    /// Needs the user: no permission, or capture failed.
    var needsAttention: Bool { !isHealthy && self != .starting }
}

@MainActor @Observable
final class AppModel {
    // Live
    private(set) var device: OutputDevice?
    private(set) var volume = VolumeInfo.unity {
        // Muting while it's quiet must still shrink the menu bar box.
        didSet { if volume.isSilent != oldValue.isSilent { onLiveChange?() } }
    }
    private(set) var liveDBFS: Double?
    private(set) var liveSPL: Double?
    private(set) var captureState: CaptureState = .starting

    // History
    private(set) var profiles: [String: DeviceProfile] = [:]
    /// Output devices that are connected right now (for the headphone jack, whatever is plugged in).
    private(set) var connectedUIDs: Set<String> = []
    /// A Bluetooth device being connected from its row, and one that just wouldn't.
    var bluetoothConnecting: String?
    var bluetoothFailed: String?
    /// The connection being made; cancelling closes it. Each attempt has its own number, so a late answer
    /// to one given up on is ignored.
    @ObservationIgnored var bluetoothConnector: BluetoothConnector?
    @ObservationIgnored var bluetoothAttempt = 0
    /// Found by the scan button, not paired yet: listed at the bottom of Devices.
    var nearbyBluetooth: [NearbyDevice] = []
    var bluetoothScanning = false
    @ObservationIgnored var bluetoothScanner: BluetoothScanner?
    @ObservationIgnored var bluetoothPairer: BluetoothPairer?
    /// Nearby devices swiped away for good.
    @ObservationIgnored var hiddenNearby = Set(UserDefaults.standard.stringArray(forKey: "hiddenNearbyBluetooth") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenNearby), forKey: "hiddenNearbyBluetooth") }
    }

    // Headphone jack
    /// macOS calls everything in the headphone jack "External Headphones": one device, whatever it is.
    /// Decibel keeps a profile per thing plugged in (their own listening and offset), most recently used
    /// first. The first is the device's own uid, so what was logged before stays with it.
    private(set) var jackOutputs: [String] = UserDefaults.standard.stringArray(forKey: "jackOutputs") ?? [] {
        didSet { if !isSnapshot { UserDefaults.standard.set(jackOutputs, forKey: "jackOutputs") } }
    }
    /// Which of them is plugged in now.
    private(set) var jackCurrent: String? = UserDefaults.standard.string(forKey: "jackCurrent") {
        didSet { if !isSnapshot { UserDefaults.standard.set(jackCurrent, forKey: "jackCurrent") } }
    }
    /// The system's own list, before the jack is swapped for what's in it; a jack appearing in it means
    /// something was just plugged in.
    @ObservationIgnored private var systemConnected: Set<String>?
    /// Opens the menu bar panel (set by the app).
    @ObservationIgnored var openPanel: (() -> Void)?
    @ObservationIgnored lazy var jackPrompt = JackPrompt(model: self)
    private(set) var summary = RangeSummary.empty
    /// The device whose page is open, and its own listening for the same period.
    var statsDevice: String? {
        didSet { if statsDevice != oldValue { reloadStats() } }
    }
    private(set) var deviceSummary = RangeSummary.empty
    /// The bar hovered in the home chart; the Devices list shows that bar's numbers meanwhile.
    var hoveredBucket: Date?
    private(set) var weeklyDose = 0.0
    var range: TimeRange = .week {
        didSet { periodOffset = 0; reloadStats() }
    }
    /// Devices with any listening at all, so the Devices list doesn't change with the period shown.
    private(set) var devicesEverUsed: Set<String> = []
    /// Bluetooth headphones and speakers paired with this Mac (as in its Bluetooth settings), listed in
    /// Devices whether or not they've been listened on.
    private(set) var pairedBluetooth: Set<String> = []
    /// Paired ones removed from Devices: not brought back until they're played through again.
    @ObservationIgnored private var unsavedPaired: Set<String> = []
    @ObservationIgnored private var forgottenPaired = Set(UserDefaults.standard.stringArray(forKey: "forgottenPairedBluetooth") ?? []) {
        didSet { UserDefaults.standard.set(Array(forgottenPaired), forKey: "forgottenPairedBluetooth") }
    }
    /// 0 = the current period; −1 the one before, and so on (scrolled in the chart).
    private(set) var periodOffset = 0

    /// Whether one step back (−1) or forward (+1) has anything to show: not past now, not before the first listening.
    func canShiftPeriod(_ delta: Int) -> Bool {
        let next = min(0, periodOffset + delta)
        guard next != periodOffset else { return false }
        if delta < 0 {
            if !firstListeningLoaded {
                firstListeningCache = try? store.firstListening()
                firstListeningLoaded = true
            }
            guard let first = firstListeningCache, range.interval(now: Date(), offset: next).end > first else { return false }
        }
        return true
    }
    /// Cached so the swipe can ask on every frame without touching the database.
    @ObservationIgnored private var firstListeningCache: Date?
    @ObservationIgnored private var firstListeningLoaded = false

    /// One scroll step back (−1) or forward (+1). Stops at now and at the first recorded listening.
    @discardableResult
    func shiftPeriod(_ delta: Int) -> Bool {
        guard canShiftPeriod(delta) else { return false }
        let next = min(0, periodOffset + delta)
        periodOffset = next
        reloadStats()
        return true
    }

    var page: PanelPage = .home
    /// Where "Back" goes from a sub-page.
    var backPage: PanelPage = .home

    func goBack() {
        // A measurement's page goes back to the history, which still goes back to Loudness.
        if case .loudnessEntry = page { page = .loudnessHistory; return }
        if page == .sync {
            // Left before Start Syncing: a Mac paired meanwhile is let go (it hears it, and goes back to the
            // codes), so next time starts from the codes, not halfway. The code shown keeps its minute (back
            // in time, it's still there); then syncing goes off, as if never turned on.
            if syncEnabled, !syncSetUp {
                for mac in linkedMacs { link?.disconnect(mac.id) }
                if pairingCode == nil, linkedMacs.isEmpty { syncEnabled = false }
            }
            page = .settings
            return
        }
        page = backPage
        backPage = .home
    }

    // Loudness (LUFS) measurement for delivery checks
    private(set) var loudness: LoudnessReading?
    private(set) var loudnessRunning = false
    /// The user's own loudness targets, in the order they were made.
    private(set) var customTargets: [CustomLoudnessTarget] = AppModel.loadCustomTargets() {
        didSet {
            if let data = try? JSONEncoder.stable.encode(customTargets) {
                UserDefaults.standard.set(data, forKey: "customLoudnessTargets")
            }
        }
    }
    var loudnessTarget = LoudnessTarget(storageKey: UserDefaults.standard.string(forKey: "loudnessTarget"),
                                        customs: AppModel.loadCustomTargets()) {
        didSet {
            UserDefaults.standard.set(loudnessTarget.storageKey, forKey: "loudnessTarget")
            // Switching mid-measurement: pause, so the user decides whether to carry on or start over.
            if loudnessTarget != oldValue, loudnessRunning {
                stopLoudness()
                loudnessNotice = L("Paused because you changed the target. Resume to continue, or reset to start over.")
            }
        }
    }
    /// Past measurements, newest first.
    private(set) var loudnessHistory: [LoudnessEntry] = []
    /// The history row of the measurement on screen (set once it's first saved), and when it began.
    @ObservationIgnored private var loudnessEntryID: Int64?
    @ObservationIgnored private var loudnessStarted = Date()
    @ObservationIgnored private var loudnessTitle: String?
    /// The reading as it was last saved: equal to `loudness` means "saved, nothing new since".
    private(set) var savedLoudness: LoudnessReading?
    var loudnessIsSaved: Bool { savedLoudness != nil && savedLoudness == loudness }
    var canSaveLoudness: Bool { loudness?.integrated != nil && !loudnessIsSaved }

    /// The file the measurement on screen came from (dropped on the card), instead of live sound.
    private(set) var loudnessFile: String?
    /// While a dropped file is being measured: its name and how far along (0…1).
    private(set) var fileProgress: (name: String, done: Double)?
    @ObservationIgnored private var fileTask: Task<Void, Never>?

    /// A short note in the loudness card, e.g. why the measurement paused. Cleared on resume or reset.
    var loudnessNotice: String?
    var targetLUFS: Double { loudnessTarget.lufs }

    /// Where the loudness measurement listens: nil = all audio, otherwise one app by name ("DaVinci Resolve").
    var loudnessSource: String? = UserDefaults.standard.string(forKey: "loudnessSource") {
        didSet {
            guard loudnessSource != oldValue else { return }
            UserDefaults.standard.set(loudnessSource, forKey: "loudnessSource")
            // A new source is a new measurement.
            if loudnessRunning { stopLoudness() }
            capture.loudness.pause()
            appLoudness.pause()
            loudness = nil
            loudnessFile = nil
        }
    }
    /// Apps registered with Core Audio right now, for the source menu.
    private(set) var audioApps: [String] = []
    /// Choosing one app needs process taps (macOS 14.2+).
    var canPickLoudnessSource: Bool { usesTap }
    @ObservationIgnored private let appLoudness = LoudnessFeed()
    @ObservationIgnored private var sourceTap: SystemAudioSource?
    @ObservationIgnored private var sourceTapProcesses: Set<AudioObjectID> = []
    @ObservationIgnored private var sourceTapBusy = false
    private var activeLoudness: LoudnessFeed { loudnessSource == nil ? capture.loudness : appLoudness }

    /// The target as a plain value: −14 and −23 keep their notes; anything else is one custom target, reused.
    func setTargetLUFS(_ value: Double) {
        let v = (min(0, max(-40, value)) * 10).rounded() / 10
        if v == LoudnessTarget.social.lufs { loudnessTarget = .social; return }
        if v == LoudnessTarget.broadcast.lufs { loudnessTarget = .broadcast; return }
        let id: UUID
        if case .custom(let t) = loudnessTarget { id = t.id } else { id = customTargets.first?.id ?? UUID() }
        saveCustomTarget(CustomLoudnessTarget(id: id, name: "", lufs: v))
    }

    /// Adds a new target or updates an existing one (same id), and selects it.
    func saveCustomTarget(_ target: CustomLoudnessTarget) {
        var t = target
        t.lufs = (min(0, max(-40, t.lufs)) * 10).rounded() / 10
        if let i = customTargets.firstIndex(where: { $0.id == t.id }) {
            customTargets[i] = t
        } else {
            customTargets.append(t)
        }
        loudnessTarget = .custom(t)
    }

    func deleteCustomTarget(_ id: UUID) {
        customTargets.removeAll { $0.id == id }
        if case .custom(let t) = loudnessTarget, t.id == id { loudnessTarget = .social }
    }

    private static func loadCustomTargets() -> [CustomLoudnessTarget] {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "customLoudnessTargets"),
           let targets = try? JSONDecoder().decode([CustomLoudnessTarget].self, from: data) {
            return targets
        }
        // Earlier versions saved bare values. Convert once and store, so the ids stay the same afterwards.
        let migrated = (defaults.array(forKey: "customLUFSTargets") as? [Double] ?? []).map {
            CustomLoudnessTarget(name: "Custom", lufs: $0)
        }
        if let data = try? JSONEncoder.stable.encode(migrated) {
            defaults.set(data, forKey: "customLoudnessTargets")
            defaults.removeObject(forKey: "customLUFSTargets")
        }
        return migrated
    }

    /// The coloured level next to the ear in the menu bar (some find it distracting).
    var showLevelInMenuBar: Bool = UserDefaults.standard.object(forKey: "showLevelInMenuBar") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showLevelInMenuBar, forKey: "showLevelInMenuBar")
            onLiveChange?()
        }
    }
    /// The keyboard's volume keys drive the GameHub (needs Accessibility access).
    var gameHubKeys: Bool = UserDefaults.standard.bool(forKey: "gameHubKeys") {
        didSet {
            UserDefaults.standard.set(gameHubKeys, forKey: "gameHubKeys")
            updateVolumeKeys(ask: gameHubKeys)
        }
    }
    /// Volume keys are on but macOS hasn't allowed Decibel to catch them yet.
    private(set) var volumeKeysNeedAccess = false
    /// Pressing Control twice opens or closes the panel from anywhere (needs Accessibility access too).
    var controlTwice: Bool = UserDefaults.standard.object(forKey: "controlTwice") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(controlTwice, forKey: "controlTwice")
            updateDoubleControl(ask: controlTwice)
        }
    }
    /// What opens the panel from anywhere (on while `controlTwice` is): one or two keys, pressed or tapped.
    var openCombo: KeyCombo = KeyCombo.load("openCombo", fallback: .controlTwice) ?? .controlTwice {
        didSet {
            if !isSnapshot { KeyCombo.save(openCombo, as: "openCombo") }
            doubleControl.combo = openCombo
        }
    }
    /// Control twice is on but macOS hasn't allowed Decibel to listen for it yet.
    private(set) var controlTwiceNeedsAccess = false
    @ObservationIgnored let doubleControl = DoubleControl()
    @ObservationIgnored let gameHub = GameHub()
    /// Sony headphones' own EQ, over their Bluetooth control channel.
    @ObservationIgnored let sony = SonyHeadset()
    /// Devices with no EQ Decibel can set (the Mac's speakers, AirPods, Bose) get Decibel's own:
    /// other apps' sound runs through it on the way out.
    @ObservationIgnored let softwareEQ = SoftwareEQ()
    @ObservationIgnored private let volumeKeys = VolumeKeys()
    @ObservationIgnored private let hud = VolumeHUD()
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    @ObservationIgnored var onLiveChange: (() -> Void)?
    @ObservationIgnored let store: DecibelStore
    @ObservationIgnored let updater = Updater()
    @ObservationIgnored let nowPlaying = NowPlaying()
    @ObservationIgnored private let capture: SystemAudioSource = {
        if #available(macOS 14.2, *) { return SystemAudioTap() }
        return SystemAudioCapture()
    }()
    /// Core Audio taps need only "System Audio Recording Only" (no screen-sharing indicator).
    @ObservationIgnored private var usesTap: Bool { !(capture is SystemAudioCapture) }
    @ObservationIgnored private var lastPlaybackAt = Date.distantPast
    @ObservationIgnored private var lastSoundAt = Date.distantPast
    @ObservationIgnored private var pausing = false
    @ObservationIgnored private var startInFlight = false
    /// Set while the tap is paused because it only heard silence; holds the apps that had output open then.
    @ObservationIgnored private var silencePausedPlayers: Set<pid_t>?
    @ObservationIgnored private var lastVolume: VolumeInfo?

    /// Other processes with audio output running (process taps only; ScreenCaptureKit always runs).
    private var playingProcesses: Set<pid_t> {
        if #available(macOS 14.2, *), usesTap { return AudioActivity.playingProcesses() }
        return [0]
    }
    @ObservationIgnored private let monitor = OutputDeviceMonitor()
    @ObservationIgnored private var pending: [DecibelStore.MinuteKey: LevelAccumulator] = [:]
    @ObservationIgnored private var lastLevelAt = Date.distantPast
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private let verbose = CommandLine.arguments.contains("--verbose")

    init(store: DecibelStore) {
        self.store = store
        profiles = Dictionary(uniqueKeysWithValues: ((try? store.devices()) ?? []).map { ($0.uid, $0) })
        // Speaker defaults used to describe music rather than full scale; move untouched profiles over.
        for var p in profiles.values where !p.calibrated && OffsetDefaults.shared.custom[p.uid] == nil
            && p.offset == p.kind.previousDefaultOffset
            && p.offset != p.kind.defaultOffset {
            p.offset = p.kind.defaultOffset
            profiles[p.uid] = p
            try? store.save(p, byUser: false)
        }
        // Headsets whose offset has since been measured: untouched profiles take the measured value.
        for var p in profiles.values where !p.calibrated && OffsetDefaults.shared.custom[p.uid] == nil
            && p.kind == .headphones && p.offset == p.kind.defaultOffset && p.offset != p.modelDefault {
            p.offset = p.modelDefault
            profiles[p.uid] = p
            try? store.save(p, byUser: false)
        }
        // SteelSeries Arctis headsets used to be taken for speakers.
        for var p in profiles.values where !p.calibrated && OffsetDefaults.shared.custom[p.uid] == nil
            && p.kind == .externalSpeakers
            && DeviceProfile.guessKind(name: p.name, transport: p.transport) == .headphones {
            p.kind = .headphones
            p.offset = p.modelDefault
            profiles[p.uid] = p
            try? store.save(p, byUser: false)
        }
    }

    /// Set by `--snapshot` (renders the panel to a PNG without capturing audio).
    @ObservationIgnored var isSnapshot = false

    func loadCurrentDevice() {
        deviceChanged(OutputDeviceMonitor.defaultOutputDevice())
    }

    /// A finished sample measurement for `--snapshot --page loudness --demo`.
    func applyDemoLoudness() {
        loudness = LoudnessReading(momentary: -15.8, shortTerm: -14.1, integrated: -14.5,
                                   maxMomentary: -9.5, shortTermMax: -12.9, range: 7.4, truePeak: -2.9, seconds: 154,
                                   curve: DemoData.curve(seconds: 154, around: -15.5, seed: 3))
        loudnessRunning = true
    }

    /// Live state for `--snapshot --demo` (AirPods playing at a comfortable level).
    func applyDemo() {
        profiles = Dictionary(uniqueKeysWithValues: ((try? store.devices()) ?? []).map { ($0.uid, $0) })
        let p = DemoData.headphones
        device = OutputDevice(id: 0, uid: p.uid, name: p.name, transport: p.transport)
        volume = VolumeInfo(scalar: 0.56, decibels: -12, muted: false, hasControl: true)
        liveDBFS = -15
        liveSPL = 71
        captureState = .running
        connectedUIDs = [p.uid, DemoData.mac.uid]
    }

    /// A first run with only the Mac's speakers, for `--snapshot --fresh`.
    func applyFresh() {
        profiles = Dictionary(uniqueKeysWithValues: ((try? store.devices()) ?? []).map { ($0.uid, $0) })
        let p = DemoData.mac
        device = OutputDevice(id: 0, uid: p.uid, name: p.name, transport: p.transport)
        volume = VolumeInfo(scalar: 0.5, decibels: -14, muted: false, hasControl: true)
        captureState = .running
        connectedUIDs = [p.uid]
    }

    /// The Arctis Nova Pro Omni on its GameHub, for `--snapshot --page gamehub`.
    func applyGameHubDemo() {
        let p = DeviceProfile(uid: "demo-omni", name: "Arctis Nova Pro Omni", transport: .usb,
                              kind: .headphones, offset: 100, calibrated: false)
        profiles[p.uid] = p
        device = OutputDevice(id: 0, uid: p.uid, name: p.name, transport: p.transport)
        gameHub.applyDemo()
        volume = gameHub.volumeInfo(muted: false)
        page = .device(p.uid)
    }

    /// Headphones on the Mac's jack, for `--snapshot --page calibrate wired`.
    func applyWiredDemo() {
        let p = DeviceProfile(uid: "demo-jack", name: "External Headphones", transport: .builtIn,
                              kind: .headphones, offset: 100, calibrated: false)
        let omni = DeviceProfile(uid: "demo-omni", name: "Arctis Nova Pro Omni", transport: .usb,
                                 kind: .headphones, offset: 100, calibrated: false)
        let pods = DeviceProfile(uid: "demo-pods", name: "AirPods Pro", transport: .bluetooth,
                                 kind: .headphones, offset: 96, calibrated: false)
        for q in [p, omni, pods] { profiles[q.uid] = q }
        connectedUIDs = [p.uid, omni.uid]
        device = OutputDevice(id: 0, uid: p.uid, name: p.name, transport: p.transport)
    }

    var currentProfile: DeviceProfile? { device.flatMap { profiles[$0.uid] } }

    func start() {
        monitor.onChange = { [weak self] device in self?.deviceChanged(device) }
        monitor.onDevicesChange = { [weak self] in self?.refreshConnected() }
        gameHub.onChange = { [weak self] in
            guard let self, let device = self.device else { return }
            self.volume = self.readVolume(device)
        }
        gameHub.start()
        gameHub.equalizer.onRestored = { [weak self] at in
            guard let self else { return }
            let name = self.profiles.values.first { GameHub.isGameHubAudio(name: $0.name, transport: $0.transport) }?.displayName
            self.notifyEQ(device: name ?? "Arctis", changed: at)
        }
        // The level meter hears each EQ as the device plays it.
        softwareEQ.onChange = { [weak self] in self?.updateMeterEQ() }
        sony.equalizer.onCurve = { [weak self] in self?.updateMeterEQ() }
        gameHub.equalizer.onCurve = { [weak self] in self?.updateMeterEQ() }
        softwareEQ.onRestored = { [weak self] uid, at in
            guard let self else { return }
            self.notifyEQ(device: self.profiles[uid]?.displayName ?? L("Mac speakers"), changed: at)
        }
        sony.equalizer.onRestored = { [weak self] at in
            guard let self else { return }
            self.notifyEQ(device: self.sony.uid.flatMap { self.profiles[$0]?.displayName } ?? L("headphones"), changed: at)
        }
        monitor.start()
        loadPairedBluetooth()
        volumeKeys.handler = { [weak self] key, fine in self?.volumeKey(key, fine: fine) ?? false }
        updateVolumeKeys(ask: false)

        capture.onLevel = { [weak self] level in
            Task { @MainActor in self?.handleSecond(level) }
        }
        let showReading: (LoudnessReading) -> Void = { [weak self] reading in
            Task { @MainActor in
                guard let self, self.loudnessRunning else { return }
                self.loudness = reading
                self.noteLoudnessTitle()
            }
        }
        capture.loudness.onUpdate = showReading
        appLoudness.onUpdate = showReading
        capture.onStop = { [weak self] error in
            Task { @MainActor in self?.captureStopped(error) }
        }

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        timers = [
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            },
            Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            },
        ]

        reloadStats()
        startCapture()
        updater.startAutomaticChecks()
    }

    // MARK: Capture & permission

    /// `force` starts the tap even when nothing is playing (so the permission prompt appears now).
    func startCapture(force: Bool = false) {
        // Show the explanation before the system prompt on first run. After that, let macOS decide:
        // CGPreflightScreenCaptureAccess() can report false while system audio capture is allowed.
        guard UserDefaults.standard.bool(forKey: "askedForAudioCapture")
                || (!usesTap && CGPreflightScreenCaptureAccess()) else {
            captureState = .needsPermission
            return
        }
        guard !capture.isRunning else { captureState = .running; return }
        guard !startInFlight else { return }   // never run two taps at once
        guard force || !playingProcesses.isEmpty else {
            captureState = .waiting
            onLiveChange?()
            return
        }
        lastPlaybackAt = Date()
        lastSoundAt = Date()   // grace period before a silence pause
        captureState = .starting
        startInFlight = true
        Task {
            defer { startInFlight = false }
            do {
                try await capture.start()
                captureState = .running
                log.info("System audio capture started")
            } catch {
                log.error("Capture failed: \(error.localizedDescription, privacy: .public)")
                let declined = (error as NSError).domain == SCStreamErrorDomain
                    && (error as NSError).code == SCStreamError.userDeclined.rawValue
                captureState = declined ? .needsPermission : .failed(error.localizedDescription)
            }
            onLiveChange?()
        }
    }

    func requestPermission() {
        UserDefaults.standard.set(true, forKey: "askedForAudioCapture")
        // The tap asks for "System Audio Recording Only" when it starts. ScreenCaptureKit shows the
        // system prompt the first time; afterwards macOS only allows it via System Settings.
        if !usesTap, !CGRequestScreenCaptureAccess() {
            openPrivacySettings()
        }
        startCapture(force: true)
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The app's language: "en" or "nb". Follows macOS until picked in Settings.
    var language: String { Bundle.main.preferredLocalizations.first == "nb" ? "nb" : "en" }

    /// Switching language restarts Decibel (macOS picks an app's language at launch) and comes back to Settings.
    func setLanguage(_ code: String) {
        guard code != language else { return }
        UserDefaults.standard.set([code], forKey: "AppleLanguages")
        UserDefaults.standard.set(true, forKey: "openSettingsOnLaunch")
        relaunch()
    }

    func relaunch(background: Bool = false) {
        flush()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        if background { config.arguments = ["--background"]; config.activates = false }
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private func captureStopped(_ error: Error) {
        log.error("Capture stopped: \(error.localizedDescription, privacy: .public)")
        captureState = .failed(error.localizedDescription)
        // Typically sleep/wake or a display change; try again shortly.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.capture.isRunning else { return }
            self.startCapture()
        }
    }

    // MARK: Levels

    private func handleSecond(_ dbfs: Double?) {
        if calibrating { setLive(dbfs: nil, spl: nil); return }
        lastLevelAt = Date()
        if dbfs != nil { lastSoundAt = lastLevelAt }
        guard let dbfs, let device, let profile = profiles[device.uid] else {
            setLive(dbfs: nil, spl: nil)
            return
        }
        volume = readVolume(device)
        guard !volume.isSilent, let volumeDB = volume.decibels else {
            setLive(dbfs: dbfs, spl: nil)
            return
        }
        let spl = dbfs + volumeDB + profile.offset
        // Down to 0 dB(A) counts; below that is treated as silence, never shown as "−5 dB".
        guard spl >= DecibelStore.audibleFloor else {
            setLive(dbfs: dbfs, spl: nil)
            return
        }
        setLive(dbfs: dbfs, spl: spl)

        let minute = Int64(Date().timeIntervalSince1970) / 60 * 60
        pending[.init(minute: minute, uid: device.uid), default: .init()].add(db: spl)

        if verbose {
            print(String(format: "level %@ dBFS=%.1f vol=%.1fdB offset=%.1f -> %.1f dB(A)",
                         device.name, dbfs, volumeDB, profile.offset, spl))
        }
        log.debug("level \(device.name, privacy: .public) dbfs=\(dbfs) spl=\(spl)")
    }

    private func setLive(dbfs: Double?, spl: Double?) {
        liveDBFS = dbfs
        if liveSPL != spl {
            liveSPL = spl
            onLiveChange?()
        }
    }

    private func tick() {
        if let device { volume = readVolume(device) }
        if volumeKeysNeedAccess, volumeKeys.start() { volumeKeysNeedAccess = false }
        // Touching the volume is a good hint that sound is (about to be) playing.
        if let lastVolume, lastVolume.scalar != volume.scalar || lastVolume.muted != volume.muted { wake() }
        lastVolume = volume
        refreshAudioApps()
        followPlayback()
        // No buffers for a while: nothing is playing.
        if Date().timeIntervalSince(lastLevelAt) > 2.5, liveSPL != nil || liveDBFS != nil {
            setLive(dbfs: nil, spl: nil)
        }
    }

    /// Runs the tap only while there is something to hear, so the purple "System Audio Recording"
    /// indicator only shows while there is something to measure:
    /// - no app has audio output open: pause after 5 s;
    /// - apps have output open but the tap hears only silence for 15 s (Resolve, Teams and browsers
    ///   often keep output running silently): pause until a new app starts playing, the volume or
    ///   output device changes, or the panel is opened.
    private func followPlayback() {
        guard usesTap, !pausing, captureState.isHealthy || captureState == .starting else { return }
        let players = playingProcesses

        // A loudness measurement needs every second of the programme, quiet parts included.
        if loudnessRunning {
            if loudnessSource == nil {
                if captureState == .waiting { startCapture(force: true) }
                return
            }
            updateSourceTap()   // one app: its own tap; the hearing tap carries on as usual
        }

        if players.isEmpty {
            silencePausedPlayers = nil
            if capture.isRunning, Date().timeIntervalSince(lastPlaybackAt) > 5 {
                pause(reason: "Nothing playing")
            }
            return
        }
        lastPlaybackAt = Date()
        if captureState == .waiting {
            if let paused = silencePausedPlayers {
                guard !players.subtracting(paused).isEmpty else { return }
                log.info("New app playing; resuming audio tap")
            }
            silencePausedPlayers = nil
            startCapture()
        } else if capture.isRunning, Date().timeIntervalSince(lastSoundAt) > 15 {
            pause(reason: "Only silence", players: players)
        }
    }

    /// Starts or resumes the loudness measurement; the tap stays on while it runs.
    func startLoudness() {
        loudnessNotice = nil
        let fresh = loudness == nil
        if fresh {
            loudness = .empty
            loudnessEntryID = nil
            loudnessStarted = Date()
            loudnessTitle = nil
            savedLoudness = nil
            loudnessFile = nil
        }
        noteLoudnessTitle()
        loudnessRunning = true
        silencePausedPlayers = nil
        activeLoudness.start(reset: fresh)
        if loudnessSource == nil {
            if !capture.isRunning { startCapture(force: true) }
        } else {
            updateSourceTap()
        }
        log.info("Loudness measurement \(fresh ? "started" : "resumed", privacy: .public) (\(self.loudnessSource ?? "all audio", privacy: .public))")
    }

    /// Pauses; the values so far stay on screen and resume from there.
    func stopLoudness() {
        loudnessRunning = false
        activeLoudness.pause()
        stopSourceTap()
        log.info("Loudness measurement paused")
    }

    /// Stops and clears the measurement, back to the Start button.
    func resetLoudness() {
        loudnessNotice = nil
        if loudnessRunning { stopLoudness() }   // not saved: Reset throws the measurement away
        fileTask?.cancel()
        fileProgress = nil
        loudnessFile = nil
        activeLoudness.reset()
        loudness = nil
    }

    /// Measures a dropped file all at once; its result replaces what's on screen (live measuring stops).
    func measureFile(_ url: URL) {
        guard FileLoudness.accepts(url) else {
            loudnessNotice = L("Decibel measures audio and video files.")
            return
        }
        if loudnessRunning { stopLoudness() }
        fileTask?.cancel()
        activeLoudness.reset()
        let name = url.deletingPathExtension().lastPathComponent
        loudness = nil
        loudnessNotice = nil
        loudnessFile = name
        fileProgress = (name, 0)
        log.info("Loudness: measuring a file")
        fileTask = Task { [weak self] in
            do {
                let reading = try await FileLoudness.measure(url) { done in
                    Task { @MainActor [weak self] in
                        if self?.fileProgress?.name == name { self?.fileProgress = (name, done) }
                    }
                }
                guard let self, !Task.isCancelled else { return }
                withAnimation(.smooth(duration: 0.35)) {
                    self.fileProgress = nil
                    self.loudness = reading
                    self.loudnessEntryID = nil
                    self.loudnessStarted = Date()
                    self.loudnessTitle = name
                    self.savedLoudness = nil
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                withAnimation(.smooth(duration: 0.25)) {
                    self.fileProgress = nil
                    self.loudnessFile = nil
                    self.loudnessNotice = error.localizedDescription
                }
            }
        }
    }

    /// The first song seen playing during the measurement names it.
    func noteLoudnessTitle() {
        guard loudnessTitle == nil, loudnessFile == nil, let t = nowPlaying.track, t.isPlaying, !t.title.isEmpty else { return }
        loudnessTitle = t.artist.isEmpty ? t.title : "\(t.title) – \(t.artist)"
    }

    /// The Save button: writes the measurement on screen to the history (updating its row if it was
    /// saved before, so saving again after resuming doesn't make a second one).
    func saveLoudnessEntry() {
        guard let r = loudness, let integrated = r.integrated else { return }
        let entry = LoudnessEntry(id: loudnessEntryID, started: loudnessStarted,
                                  title: loudnessTitle ?? loudnessSource ?? L("All apps"),
                                  source: loudnessFile != nil ? L("File") : loudnessSource,
                                  integrated: integrated, truePeak: r.truePeak, range: r.range,
                                  seconds: r.seconds, target: targetLUFS, curve: r.curve)
        do {
            loudnessEntryID = try store.save(entry)
            savedLoudness = r
            loudnessHistory = try store.loudnessHistory()
        } catch {
            log.error("Saving loudness failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func deleteLoudnessEntry(_ entry: LoudnessEntry) {
        guard let id = entry.id else { return }
        try? store.deleteLoudness(id: id)
        if id == loudnessEntryID { loudnessEntryID = nil; savedLoudness = nil }
        loudnessHistory.removeAll { $0.id == id }
    }

    func setLoudnessEntryHidden(_ entry: LoudnessEntry, _ hidden: Bool) {
        guard let id = entry.id else { return }
        try? store.setLoudnessHidden(id: id, hidden)
        if let i = loudnessHistory.firstIndex(where: { $0.id == id }) { loudnessHistory[i].hidden = hidden }
    }

    func renameLoudnessEntry(_ entry: LoudnessEntry, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = entry.id, !title.isEmpty, title != entry.title else { return }
        try? store.renameLoudness(id: id, title: title)
        // Saving the same measurement again keeps the new name.
        if id == loudnessEntryID { loudnessTitle = title }
        if let i = loudnessHistory.firstIndex(where: { $0.id == id }) { loudnessHistory[i].title = title }
    }

    func clearLoudnessHistory() {
        try? store.clearLoudnessHistory()
        loudnessEntryID = nil
        savedLoudness = nil
        loudnessHistory = []
    }

    /// Keeps a tap on exactly the chosen app's audio processes. Apps add processes as they go
    /// (a new browser tab, Resolve starting playback), so this re-runs every second while measuring.
    private func updateSourceTap() {
        guard #available(macOS 14.2, *), usesTap, loudnessRunning, let app = loudnessSource, !sourceTapBusy else { return }
        let objects = Set((AudioActivity.clients() ?? []).filter { AudioActivity.appName($0.pid) == app }.map(\.object))
        guard objects != sourceTapProcesses || (sourceTap == nil && !objects.isEmpty) else { return }
        sourceTapProcesses = objects
        sourceTapBusy = true
        let old = sourceTap
        sourceTap = nil
        Task {
            await old?.stop()
            if !objects.isEmpty {
                let tap = SystemAudioTap(processes: Array(objects), loudness: appLoudness)
                do {
                    try await tap.start()
                    sourceTap = tap
                    log.info("Loudness source tap on \(app, privacy: .public) (\(objects.count) process(es))")
                } catch {
                    log.error("Loudness source tap failed: \(error.localizedDescription, privacy: .public)")
                    sourceTapProcesses = []
                }
            }
            sourceTapBusy = false
        }
    }

    private func stopSourceTap() {
        let old = sourceTap
        sourceTap = nil
        sourceTapProcesses = []
        Task { await old?.stop() }
    }

    /// Apps worth measuring: regular apps that are playing right now, plus known media apps while they're open.
    private func refreshAudioApps() {
        guard #available(macOS 14.2, *), usesTap else { return }
        let regular = Dictionary(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap { app -> (String, Bool)? in
                    guard let url = app.bundleURL, !url.path.hasPrefix("/System/") else { return nil }
                    return (url.deletingPathExtension().lastPathComponent, true)
                },
            uniquingKeysWith: { a, _ in a })
        var names = Set<String>()
        for client in AudioActivity.clients() ?? [] {
            guard let name = AudioActivity.appName(client.pid), regular[name] != nil else { continue }
            if client.playing || Self.isMediaApp(name) { names.insert(name) }
        }
        let sorted = names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if sorted != audioApps { audioApps = sorted }
    }

    /// Editors, players and browsers people check loudness from.
    private static func isMediaApp(_ name: String) -> Bool {
        let prefixes = ["DaVinci Resolve", "Final Cut", "Adobe Premiere", "Adobe Audition", "Adobe After Effects",
                        "Logic Pro", "GarageBand", "Ableton", "Pro Tools", "Reaper", "Spotify", "Music", "TV",
                        "QuickTime Player", "VLC", "IINA", "Arc", "Google Chrome", "Safari", "Firefox",
                        "Microsoft Edge", "Brave Browser", "Opera", "Vivaldi", "YouTube", "Tidal", "Deezer"]
        return prefixes.contains { name == $0 || name.hasPrefix($0 + " ") }
    }

    /// Resume a silence pause right away (panel opened, volume or device changed).
    func wake() {
        guard silencePausedPlayers != nil else { return }
        silencePausedPlayers = nil
        followPlayback()
    }

    private func pause(reason: String, players: Set<pid_t>? = nil) {
        pausing = true
        Task {
            await capture.stop()
            flush()
            silencePausedPlayers = players
            captureState = .waiting
            setLive(dbfs: nil, spl: nil)
            pausing = false
            log.info("\(reason, privacy: .public); audio tap paused")
            onLiveChange?()
        }
    }

    // MARK: Devices

    /// Volume slider in the panel header.
    func setVolume(_ scalar: Double) {
        guard let device else { return }
        if volume.source == .hardware {
            gameHub.set(scalar: scalar)
            // The bottom of the slider is silence, as with the system volume.
            let silent = scalar < 0.01
            if silent != volume.muted { OutputDeviceMonitor.setMuted(silent, of: device.id) }
        } else {
            OutputDeviceMonitor.setVolume(of: device.id, to: scalar)
        }
        volume = readVolume(device)
        wake()   // turning it up means you're listening
    }

    /// The speaker icon next to the volume slider.
    func toggleMute() {
        guard let device else { return }
        OutputDeviceMonitor.setMuted(!volume.muted, of: device.id)
        volume = readVolume(device)
        onLiveChange?()
    }

    /// The volume as macOS sees it, or as the GameHub keeps it when macOS can't change it.
    private func readVolume(_ device: OutputDevice) -> VolumeInfo {
        let info = OutputDeviceMonitor.volume(of: device.id)
        guard !info.hasControl, gameHub.drives(device) else { return info }
        return gameHub.volumeInfo(muted: info.muted)
    }

    // MARK: Volume keys

    /// `ask`: show macOS's Accessibility prompt if access is missing (only when the user turns the keys on).
    private func updateDoubleControl(ask: Bool) {
        doubleControl.combo = openCombo
        guard controlTwice else {
            doubleControl.stop()
            controlTwiceNeedsAccess = false
            return
        }
        if doubleControl.start() {
            controlTwiceNeedsAccess = false
        } else {
            controlTwiceNeedsAccess = true
            if ask { VolumeKeys.askForAccess() }
        }
    }

    /// Picks up Accessibility access allowed since the last look (called when the panel opens).
    /// `askOnce` shows macOS's prompt the first time Control twice needs it, and never again.
    func refreshKeyAccess(askOnce: Bool = false) {
        updateVolumeKeys(ask: false)
        let ask = askOnce && !UserDefaults.standard.bool(forKey: "controlTwiceAsked")
        updateDoubleControl(ask: ask)
        if ask && controlTwiceNeedsAccess { UserDefaults.standard.set(true, forKey: "controlTwiceAsked") }
    }

    private func updateVolumeKeys(ask: Bool) {
        guard gameHubKeys else {
            volumeKeys.stop()
            volumeKeysNeedAccess = false
            return
        }
        if volumeKeys.start() {
            volumeKeysNeedAccess = false
        } else {
            volumeKeysNeedAccess = true
            if ask { VolumeKeys.askForAccess() }
        }
    }

    /// Takes the key only while the GameHub is the output and answering; otherwise macOS handles it.
    private func volumeKey(_ key: VolumeKeys.Key, fine: Bool) -> Bool {
        guard gameHubKeys, let device, gameHub.drives(device), gameHub.state == .ready,
              !gameHub.otherControllerRunning, !OutputDeviceMonitor.volume(of: device.id).hasControl else { return false }
        let level = gameHub.attenuation ?? 0
        let muted = OutputDeviceMonitor.isMuted(device.id)
        switch key {
        case .up:
            if muted { OutputDeviceMonitor.setMuted(false, of: device.id) }
            else { gameHub.set(attenuation: fine ? level - 1 : GameHub.step(from: level, louder: true)) }
        case .down:
            guard !muted else { break }
            if level >= GameHub.maxAttenuation {
                OutputDeviceMonitor.setMuted(true, of: device.id)   // past the bottom: off, like macOS
            } else {
                gameHub.set(attenuation: fine ? level + 1 : GameHub.step(from: level, louder: false))
            }
        case .mute:
            OutputDeviceMonitor.setMuted(!muted, of: device.id)
        }
        volume = readVolume(device)
        hud.show(volume)
        wake()
        onLiveChange?()
        return true
    }

    /// Picks up the Mac's paired Bluetooth audio devices; ones never used get a profile (kept in memory until
    /// they're hidden, renamed or played through).
    func loadPairedBluetooth() {
        guard !isSnapshot else { return }
        var found: Set<String> = []
        for paired in Self.pairedBluetoothAudio() where !forgottenPaired.contains(paired.uid) {
            found.insert(paired.uid)
            if profiles[paired.uid] == nil {
                profiles[paired.uid] = DeviceProfile.automatic(for: paired)
                unsavedPaired.insert(paired.uid)
            }
        }
        if found != pairedBluetooth { pairedBluetooth = found }
    }

    func refreshConnected() {
        let system = OutputDeviceMonitor.connectedOutputUIDs()
        let plugged = systemConnected.map { system.subtracting($0) } ?? []   // nothing at launch
        systemConnected = system
        var connected = system
        for uid in system where isJackBase(uid) {
            connected.remove(uid)
            connected.insert(currentJack(base: uid))
        }
        connectedUIDs = connected
        if !isSnapshot { sony.follow(connected: system) }
        if !isSnapshot, let base = plugged.first(where: isJackBase), jackOutputs.contains(where: { Self.jackBase($0) == base }) {
            jackPrompt.show(base: base)
        }
    }

    private func deviceChanged(_ systemDevice: OutputDevice?) {
        let newDevice = systemDevice.map(jackStandIn)
        flush()
        wake()
        device = newDevice
        refreshConnected()
        if let newDevice {
            log.info("Output device: \(newDevice.name, privacy: .public) (\(newDevice.transport.label, privacy: .public))")
            forgottenPaired.remove(newDevice.uid)
            if profiles[newDevice.uid] == nil || unsavedPaired.contains(newDevice.uid) {
                save(DeviceProfile.automatic(for: newDevice), byUser: false)
            } else if profiles[newDevice.uid]?.name != newDevice.name {
                var p = profiles[newDevice.uid]!
                p.name = newDevice.name
                save(p, byUser: false)
            }
            volume = readVolume(newDevice)
        }
        if !isSnapshot {
            softwareEQ.follow(newDevice, applies: newDevice.map {
                SoftwareEQ.isFor(name: $0.name, transport: $0.transport, speakers: isSpeakers($0))
            } ?? false)
        }
        updateMeterEQ()
        // The tap's aggregate device runs on the output device's clock, so rebuild it.
        if usesTap, capture.isRunning {
            Task {
                await capture.stop()
                startCapture()
            }
        }
        onLiveChange?()
    }

    // MARK: Calibration

    /// While matching headsets by ear the test noise is playing; it isn't listening, so it isn't logged.
    var calibrating = false
    /// Where Loudness's Start button sits (its middle, in the tabs' space), so Calibrate's circle can sit
    /// at the same height and switching between them doesn't jump.
    var startButtonMidY: CGFloat?
    /// The headset to tick when the Calibrate tab opens (from a device page's Calibrate button).
    var calibratePreselect: String?
    /// Bumped when the panel closes, so a running match stops its noise.
    var panelCloses = 0
    /// Control held while the panel is open pins it: clicks elsewhere (looking for a file in Finder, say)
    /// leave it up until it's closed from the menu bar, with Control twice, or with the pin in the footer.
    var panelPinned = false
    /// What's held for a moment to pin or unpin the panel (one or two keys); nil: off.
    var pinCombo: KeyCombo? = KeyCombo.load("pinCombo", fallback: .controlHeld) {
        didSet { if !isSnapshot { KeyCombo.save(pinCombo, as: "pinCombo") } }
    }
    /// A shortcut field in Settings is listening: its key presses mustn't also open, close or pin the panel.
    var recordingShortcut = false { didSet { doubleControl.paused = recordingShortcut } }
    /// The wired headphones others are matched against.
    var calibrationReference: CalibrationReference? = AppModel.loadReference() {
        didSet {
            if let data = try? JSONEncoder.stable.encode(calibrationReference) {
                UserDefaults.standard.set(data, forKey: "calibrationReference")
            }
        }
    }

    private static func loadReference() -> CalibrationReference? {
        guard let data = UserDefaults.standard.data(forKey: "calibrationReference") else { return nil }
        return try? JSONDecoder().decode(CalibrationReference?.self, from: data)
    }

    /// The volume Decibel uses for a device (the GameHub's wheel included), for any connected output.
    func volumeInfo(for device: OutputDevice) -> VolumeInfo { readVolume(device) }

    /// A measured or worked-out offset: kept as the device's own, never moved by new defaults.
    func setCalibratedOffset(_ offset: Double, for uid: String) {
        guard var p = profiles[uid] else { return }
        p.offset = offset
        p.calibrated = true
        save(p)
    }

    func save(_ profile: DeviceProfile, byUser: Bool = true) {
        profiles[profile.uid] = profile
        unsavedPaired.remove(profile.uid)
        do { try store.save(profile, byUser: byUser) } catch { log.error("Saving profile failed: \(error.localizedDescription, privacy: .public)") }
    }

    /// An empty name, or the system's own, goes back to the system's.
    func rename(_ uid: String, to newName: String) {
        guard var p = profiles[uid] else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        p.customName = trimmed.isEmpty || trimmed == p.name ? nil : trimmed
        if p != profiles[uid] { save(p) }
        renameInSystem(p, to: trimmed)
    }

    /// The same name for the whole Mac, where macOS lets it change (see SystemRename).
    func renameInSystem(_ p: DeviceProfile, to name: String) {
        guard !isSnapshot, !name.isEmpty, name != p.name else { return }
        SystemRename.apply(uid: p.uid, transport: p.transport, name: name)
    }

    func setHidden(_ uid: String, _ hidden: Bool) {
        guard var p = profiles[uid], p.hidden != hidden else { return }
        p.hidden = hidden
        save(p)
    }

    /// Forgets a device and its listening history. Not the one in use: it would be back at once.
    func remove(_ uid: String) {
        guard uid != device?.uid, profiles[uid] != nil else { return }
        flush()
        pending = pending.filter { $0.key.uid != uid }
        do { try store.deleteDevice(uid) } catch {
            log.error("Removing device failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        profiles[uid] = nil
        if pairedBluetooth.contains(uid) {
            forgottenPaired.insert(uid)
            pairedBluetooth.remove(uid)
        }
        jackOutputs.removeAll { $0 == uid }
        if jackCurrent == uid { jackCurrent = nil }
        firstListeningLoaded = false
        if page == .device(uid) { page = .home }
        reloadStats()
    }

    /// Forgets the listening in one bar of the chart (say, a day of testing), on one device or all.
    func resetListening(in interval: DateInterval, device uid: String?) {
        flush()
        pending = pending.filter { key, _ in
            let t = Date(timeIntervalSince1970: TimeInterval(key.minute))
            return !(interval.start <= t && t < interval.end && (uid == nil || key.uid == uid))
        }
        do { try store.deleteMinutes(in: interval, device: uid) } catch {
            log.error("Resetting listening failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        firstListeningLoaded = false
        reloadStats()
    }

    /// What a click on "Not playing" opens (a bundle ID).
    var musicApp: String = MusicApp.resolve(UserDefaults.standard.string(forKey: MusicApp.key)) {
        didSet {
            guard musicApp != oldValue, !isSnapshot else { return }
            UserDefaults.standard.set(musicApp, forKey: MusicApp.key)
        }
    }

    // MARK: Syncing between Macs

    /// Keeps this Mac alike with the user's others through iCloud Drive (per Mac, never synced itself).
    var syncEnabled: Bool = UserDefaults.standard.bool(forKey: "syncEnabled") {
        didSet {
            guard syncEnabled != oldValue else { return }
            UserDefaults.standard.set(syncEnabled, forKey: "syncEnabled")
            updateSync()
                if !syncEnabled { forgetSync() }
        }
    }
    /// Picked which Mac to start from since syncing was turned on; until then nothing is shared (per Mac).
    private(set) var syncSetUp = UserDefaults.standard.bool(forKey: "syncSetUp")

    /// Starts syncing: every Mac takes this one's settings and calibration (nil), or this Mac takes `mac`'s.
    /// `earlier`: whose listening from before counts (nil = all of them added up).
    func startSyncing(from mac: String?, earlier: String?) {
        guard let sync else { return }
        syncSetUp = true
        UserDefaults.standard.set(true, forKey: "syncSetUp")
        sync.waiting = false
        flush()
        if let mac { sync.adopt(from: mac) } else { sync.useThisMac() }
        keepEarlierListening(from: earlier)
        // The others follow this choice instead of asking again.
        sync.startedFrom = SyncStart(settingsFrom: mac ?? syncMachineID, earlier: earlierListening)
        sync.sync()
    }

    /// Waiting here, and another Mac already syncs: start with what was picked there.
    private func follow(_ leader: String, _ start: SyncStart?) {
        guard let sync, !syncSetUp else { return }
        syncSetUp = true
        UserDefaults.standard.set(true, forKey: "syncSetUp")
        sync.waiting = false
        flush()
        if start?.settingsFrom == syncMachineID { sync.useThisMac() } else { sync.adopt(from: leader) }
        if let start {
            earlierListening = start.earlier
            UserDefaults.standard.set(earlierListening, forKey: "syncEarlierListening")
            applyEarlierListening()
        }
        sync.startedFrom = start ?? SyncStart(settingsFrom: leader, earlier: earlierListening)
        sync.sync()
    }

    /// Turned off: as if it had never been on. This Mac's files leave iCloud (the others drop its listening),
    /// Macs paired with a code are forgotten, and the next time starts with picking a Mac again.
    private func forgetSync() {
        let fm = FileManager.default
        let me = syncMachineID
        try? fm.removeItem(at: SyncEngine.defaultFolder.appendingPathComponent(me, isDirectory: true))
        try? fm.removeItem(at: SyncEngine.localFolder.appendingPathComponent(me, isDirectory: true))
        try? fm.removeItem(at: SyncEngine.inboxFolder)
        try? fm.removeItem(at: SyncEngine.disconnectedFolder)
        disconnectedMacs = []
        let d = UserDefaults.standard
        for key in [LocalLink.linkedKey, "syncSetUp", "syncSince", "syncAdoptFrom", SyncEngine.startKey] { d.removeObject(forKey: key) }
        linkedMacs = []
        syncSetUp = false
        earlierListening = ""
        d.set("", forKey: "syncEarlierListening")
        try? store.forgetRemoteMinutes()
        try? store.forgetSyncSettings()
        applyEarlierListening()
    }

    /// Bumped when settings came from another Mac, for views that read them once (the cards' order).
    private(set) var settingsRevision = 0
    @ObservationIgnored private var sync: SyncEngine?
    @ObservationIgnored private var link: LocalLink?
    /// Macs paired with a code (other Apple Accounts), over the local network.
    private(set) var linkedMacs: [LinkedMac] = LocalLink.savedLinks()
    /// Macs disconnected from: their data stays, they're no longer shown as syncing.
    private(set) var disconnectedMacs: Set<String> = AppModel.readDisconnected()

    nonisolated private static func readDisconnected() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: SyncEngine.disconnectedFolder.path)) ?? []).filter { !$0.hasPrefix(".") })
    }

    /// When a code last paired this Mac with another (either way): its first files are on their way.
    private(set) var lastPaired: Date?
    /// This Mac typed the other's code (rather than showing its own).
    /// The code was typed here (true) or shown here (false), last time a Mac was paired; nil: not known
    /// (paired by an older Decibel). The Mac it was typed on picks how syncing starts; the other waits.
    private(set) var pairedByTyping: Bool? = UserDefaults.standard.object(forKey: "syncPairedByTyping") as? Bool {
        didSet { UserDefaults.standard.set(pairedByTyping, forKey: "syncPairedByTyping") }
    }
    @ObservationIgnored private var typingCode = false

    /// Stops syncing with a paired Mac; both keep everything up to now.
    /// Off: stops syncing with it for now, still listed (the other Mac switches off too). On: again.
    func setMacConnected(_ id: String, _ on: Bool) {
        link?.setConnected(id, on)
    }

    /// Macs hidden from Sync's list (and disconnected), this Mac's own choice.
    private(set) var hiddenSyncMacs = Set(UserDefaults.standard.stringArray(forKey: "syncHiddenMacs") ?? [])

    /// Hiding disconnects it too; showing it again leaves it disconnected until switched on.
    func setSyncMacHidden(_ id: String, _ hidden: Bool) {
        if hidden { hiddenSyncMacs.insert(id); link?.setConnected(id, false) } else { hiddenSyncMacs.remove(id) }
        UserDefaults.standard.set(hiddenSyncMacs.sorted(), forKey: "syncHiddenMacs")
    }

    /// Takes it off the list on both Macs; each keeps what it has so far.
    func removeMac(_ id: String) {
        link?.disconnect(id)
    }

    /// The code this Mac shows while another types it.
    private(set) var pairingCode: String?
    /// The user's other Macs syncing with this one, and when each last wrote.
    private(set) var syncPeers: [SyncPeer] = []
    /// This Mac, as the others know it.
    var syncMachineID: String { SyncEngine.machineID() }

    /// Whose listening from before a moment counts in Hearing: "" = every Mac's added up, or "<mac>@<unix
    /// seconds>" = only that Mac's from before then. Shared by all the Macs.
    private(set) var earlierListening = UserDefaults.standard.string(forKey: "syncEarlierListening") ?? ""

    /// The Mac whose earlier listening is kept; nil = all of them.
    var earlierListeningMac: String? {
        let id = earlierListening.split(separator: "@").first.map(String.init) ?? ""
        return id.isEmpty ? nil : id
    }

    func keepEarlierListening(from mac: String?) {
        earlierListening = mac.map { "\($0)@\(Int(Date().timeIntervalSince1970))" } ?? ""
        UserDefaults.standard.set(earlierListening, forKey: "syncEarlierListening")
        applyEarlierListening()
        sync?.sync()
    }

    private func applyEarlierListening() {
        let parts = earlierListening.split(separator: "@")
        let keep = syncEnabled && parts.count == 2 ? String(parts[0]) : nil
        let before = parts.count == 2 ? Double(parts[1]) ?? 0 : 0
        guard !isSnapshot else { return }
        do { try store.setEarlierListening(keep: keep, before: before, me: syncMachineID) } catch {
            log.error("Choosing earlier listening failed: \(error.localizedDescription, privacy: .public)")
        }
        firstListeningLoaded = false
        reloadStats()
    }

    /// `--snapshot … --page sync`: a code and another Mac found.
    func demoSync(found: Bool = true, running: Bool = false, look: String = "") {
        pairingCode = "482913"; pairingCodeExpires = Date().addingTimeInterval(40)
        let studio = SyncPeer(id: "demo", name: "ECM Mac Studio", seen: look == "offline" ? Date().addingTimeInterval(-7200) : Date())
        syncPeers = !found ? [] : look == "two"
            ? [studio, SyncPeer(id: "demo2", name: "Matias’ MacBook Air", seen: Date().addingTimeInterval(-1800))] : [studio]
        if look == "busy" { syncBusy = ["demo"] }
        syncSetUp = running
    }

    /// Paired Macs something is going to or coming from right now.
    private(set) var syncBusy: Set<String> = []
    @ObservationIgnored private var busySince: [String: Date] = [:]

    /// Shown for at least a moment, so a quick transfer still reads as one.
    private func syncActivity(_ id: String, _ on: Bool) {
        if on {
            busySince[id] = Date()
            syncBusy.insert(id)
        } else {
            let shown = Date().timeIntervalSince(busySince[id] ?? .distantPast)
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, 1.5 - shown)) { [weak self] in
                guard let self, Date().timeIntervalSince(self.busySince[id] ?? .distantPast) >= 1.5 else { return }
                self.syncBusy.remove(id)
            }
        }
    }

    /// Shows a code for another Mac to type (three minutes).
    /// A new code every minute while Sync's page shows the codes.
    func showPairingCode() {
        guard !isSnapshot else { return }
        if !syncEnabled { syncEnabled = true }
        guard let link else { return }
        pairingCode = link.showCode()
        pairingCodeExpires = Date().addingTimeInterval(LocalLink.codeLife)
        let code = pairingCode
        DispatchQueue.main.asyncAfter(deadline: .now() + LocalLink.codeLife) { [weak self] in
            guard let self, self.pairingCode == code else { return }
            if self.page == .sync { self.showPairingCode(); return }
            // Gone from the page, and its code ran out: as if never turned on (unless syncing started).
            self.hidePairingCode()
            if self.syncEnabled, !self.syncSetUp, self.linkedMacs.isEmpty { self.syncEnabled = false }
        }
    }

    func hidePairingCode() {
        link?.hideCode()
        pairingCode = nil
        pairingCodeExpires = nil
    }

    /// When the code shown stops working (and a new one comes).
    private(set) var pairingCodeExpires: Date?

    /// Types another Mac's code.
    func pair(code: String, done: @escaping (Result<LinkedMac, LocalLink.PairError>) -> Void) {
        guard let link else { done(.failure(.notFound)); return }
        typingCode = true
        link.pair(code: code) { [weak self] result in
            if let self { self.linkedMacs = link.linked; self.typingCode = false }
            done(result)
        }
    }

    /// Every Mac starts from this one's settings, devices and calibration.
    func syncUseThisMac() { flush(); sync?.useThisMac() }

    /// This Mac starts from another's settings, devices and calibration.
    func syncAdopt(from mac: String) { sync?.adopt(from: mac) }

    func updateSync() {
        guard !isSnapshot, syncEnabled else {
            sync?.stop()
            sync = nil
            link?.stop()
            link = nil
            pairingCode = nil
            pairingCodeExpires = nil
            if !syncPeers.isEmpty { syncPeers = [] }
            applyEarlierListening()
            return
        }
        guard sync == nil else { return }
        applyEarlierListening()
        // Through iCloud Drive when it's on; paired Macs' files come over the network either way.
        let engine = SyncEngine(store: store, folder: SyncEngine.isAvailable ? SyncEngine.defaultFolder : SyncEngine.localFolder,
                                extraFolders: [SyncEngine.inboxFolder, SyncEngine.disconnectedFolder])
        let link = LocalLink(machine: engine.machine, name: engine.name, outbox: engine.ownFolder, inbox: SyncEngine.inboxFolder)
        link.onReceived = { [weak engine] in engine?.sync() }
        link.onLinked = { [weak self, weak link] _ in
            guard let self, let link else { return }
            self.linkedMacs = link.linked
            self.disconnectedMacs = Self.readDisconnected()
            self.pairingCode = nil
            self.lastPaired = Date()
            self.pairedByTyping = self.typingCode
        }
        link.onCodeGone = { [weak self] in self?.pairingCode = nil }
        link.onActivity = { [weak self] id, on in self?.syncActivity(id, on) }
        link.onDisconnected = { [weak self, weak link, weak engine] _ in
            guard let self, let link else { return }
            self.linkedMacs = link.linked
            self.disconnectedMacs = Self.readDisconnected()
            engine?.sync()
            // The last Mac removed: the next one paired starts over, with picking whose settings and listening.
            if self.syncSetUp, link.linked.isEmpty,
               self.syncPeers.allSatisfy({ self.disconnectedMacs.contains($0.id) }) {
                self.syncSetUp = false
                UserDefaults.standard.set(false, forKey: "syncSetUp")
                engine?.startedFrom = nil
                engine?.waiting = true
                engine?.sync()   // its old state goes now, before a Mac is paired again
            }
        }
        engine.onSynced = { [weak link] in link?.push() }
        // A setting changed here: send it within a couple of seconds, not at the next half-minute round.
        settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncSoon() }
        }
        engine.waiting = !syncSetUp
        self.link = link
        link.start()
        engine.onSettings = { [weak self] keys in self?.takeSyncedSettings(keys) }
        engine.onData = { [weak self] in self?.takeSyncedData() }
        engine.onPeerStarted = { [weak self] leader, start in
            DispatchQueue.main.async { self?.follow(leader, start) }
        }
        engine.onPeers = { [weak self] peers in
            guard let self, peers != self.syncPeers else { return }
            self.syncPeers = peers
        }
        sync = engine
        flush()
        engine.start()
    }

    @ObservationIgnored private var settingsObserver: NSObjectProtocol?
    @ObservationIgnored private var syncSoonPending = false

    private func syncSoon() {
        guard !syncSoonPending, sync != nil else { return }
        syncSoonPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.syncSoonPending = false
            self.sync?.sync()
        }
    }

    /// Writes this Mac's latest now (on quit), not at the next round.
    func syncNow() { flush(); sync?.sync() }

    /// Settings from another Mac are in UserDefaults: show them, without writing them back.
    private func takeSyncedSettings(_ keys: [String]) {
        let d = UserDefaults.standard
        Appearance.shared.reload()
        OffsetDefaults.shared.reload()
        let show = d.object(forKey: "showLevelInMenuBar") as? Bool ?? true
        if show != showLevelInMenuBar { showLevelInMenuBar = show }
        let open = KeyCombo.load("openCombo", fallback: .controlTwice) ?? .controlTwice
        if open != openCombo { openCombo = open }
        let pin = KeyCombo.load("pinCombo", fallback: .controlHeld)
        if pin != pinCombo { pinCombo = pin }
        let customs = Self.loadCustomTargets()
        if customs != customTargets { customTargets = customs }
        let target = LoudnessTarget(storageKey: d.string(forKey: "loudnessTarget"), customs: customs)
        if target != loudnessTarget { loudnessTarget = target }
        let source = d.string(forKey: "loudnessSource")
        if source != loudnessSource { loudnessSource = source }
        let nearby = Set(d.stringArray(forKey: "hiddenNearbyBluetooth") ?? [])
        if nearby != hiddenNearby { hiddenNearby = nearby }
        let forgotten = Set(d.stringArray(forKey: "forgottenPairedBluetooth") ?? [])
        if forgotten != forgottenPaired { forgottenPaired = forgotten }
        let reference = Self.loadReference()
        if reference != calibrationReference { calibrationReference = reference }
        for uid in Set(keys.filter(SyncEngine.isSyncedEQ).map { key in
            ["EQManual", "EQPreset", "EQSaved", "EQChanged", "EQ"].reduce(String(key.dropFirst(SoftwareEQ.keyPrefix.count))) {
                $0.hasSuffix($1) ? String($0.dropLast($1.count)) : $0
            }
        }) { softwareEQ.reload(uid) }
        let music = MusicApp.resolve(d.string(forKey: MusicApp.key))
        if music != musicApp { musicApp = music }
        let earlier = d.string(forKey: "syncEarlierListening") ?? ""
        if earlier != earlierListening {
            earlierListening = earlier
            applyEarlierListening()
        }
        settingsRevision += 1
        // macOS picks an app's language at launch: a new one from another Mac needs a quiet restart.
        if keys.contains("AppleLanguages"), let code = d.stringArray(forKey: "AppleLanguages")?.first,
           (code.hasPrefix("nb") ? "nb" : "en") != language {
            relaunch(background: true)
        }
    }

    /// Listening, devices or measurements came from another Mac.
    private func takeSyncedData() {
        profiles = Dictionary(uniqueKeysWithValues: ((try? store.devices()) ?? []).map { ($0.uid, $0) })
            .merging(profiles.filter { unsavedPaired.contains($0.key) }) { saved, _ in saved }
        firstListeningLoaded = false
        reloadStats()
    }

    // MARK: Persistence & stats

    func flush() {
        guard !pending.isEmpty else { return }
        let entries = pending
        pending.removeAll()
        do {
            try store.add(entries)
        } catch {
            log.error("Writing minutes failed: \(error.localizedDescription, privacy: .public)")
            for (k, v) in entries { pending[k, default: .init()].add(seconds: v.seconds, energy: v.energy) }
        }
        reloadStats()
    }

    func reloadStats() {
        do {
            summary = try store.summary(for: range, offset: periodOffset)
            deviceSummary = try statsDevice.map { try store.summary(for: range, offset: periodOffset, device: $0) } ?? .empty
            devicesEverUsed = try store.devicesEverUsed()
            weeklyDose = try store.weeklyDose()
            loudnessHistory = try store.loudnessHistory()
        } catch {
            log.error("Loading stats failed: \(error.localizedDescription, privacy: .public)")
        }
        checkDoseNotification()
    }

    /// "Your EQ is still on": the curve changed before the Mac slept or restarted has reached the device.
    private func notifyEQ(device: String, changed: Date) {
        guard !isSnapshot else { return }
        let when = RelativeDateTimeFormatter()
        when.dateTimeStyle = .named
        let content = UNMutableNotificationContent()
        content.title = L("EQ applied to %@", device)
        content.body = L("The changes you made %@ are saved and in use.", when.localizedString(for: changed, relativeTo: Date()))
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "eq-restored", content: content, trigger: nil))
    }

    private func checkDoseNotification() {
        // Snapshots and the self-test run on sample data: no notifications, no flags written.
        guard !isSnapshot, !["--snapshot", "--selftest"].contains(where: CommandLine.arguments.contains) else { return }
        let key = "notifiedWeeklyDose"
        let defaults = UserDefaults.standard
        if weeklyDose >= 1, !defaults.bool(forKey: key) {
            defaults.set(true, forKey: key)
            let content = UNMutableNotificationContent()
            content.title = L("7-day listening limit reached")
            content.body = L("You've reached 100% of the recommended weekly sound dose (80 dB for 40 hours). Consider turning the volume down.")
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "weekly-dose", content: content, trigger: nil))
        } else if weeklyDose < 0.95 {
            defaults.set(false, forKey: key)
        }
        // A heads-up at 80 %, while there's still time to turn it down.
        let early = "notifiedWeeklyDose80"
        if weeklyDose >= 0.8, weeklyDose < 1, !defaults.bool(forKey: early) {
            defaults.set(true, forKey: early)
            let hours = Int(((1 - weeklyDose) * 40).rounded())
            let content = UNMutableNotificationContent()
            content.title = L("80% of this week's sound dose")
            content.body = L("About %lld hours left at 80 dB. Turning it down a little helps.", hours)
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "weekly-dose-80", content: content, trigger: nil))
        } else if weeklyDose < 0.75 {
            defaults.set(false, forKey: early)
        }
    }

    // MARK: Launch at login

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("Login item: \(error.localizedDescription, privacy: .public)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Turn on launch-at-login once, when running from /Applications (not from a build folder).
    func configureLoginItemOnFirstRun() {
        let key = "configuredLoginItem"
        guard !UserDefaults.standard.bool(forKey: key),
              Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        UserDefaults.standard.set(true, forKey: key)
        setLaunchAtLogin(true)
    }
}

// MARK: - Headphone jack

extension AppModel {
    /// Beyerdynamic and Edifier speakers sharing the jack, for `--snapshot --page jack`.
    func applyJackDemo() {
        let beyer = DeviceProfile(uid: "demo-jack", name: "External Headphones", transport: .builtIn,
                                  kind: .headphones, offset: 114.5, calibrated: true, customName: "Beyer DT 990 Pro")
        let edifier = DeviceProfile(uid: "demo-jack#e1", name: "External Headphones", transport: .builtIn,
                                    kind: .externalSpeakers, offset: 85, calibrated: false, customName: "Edifier Speakers")
        for p in [beyer, edifier] { profiles[p.uid] = p }
        jackOutputs = [beyer.uid, edifier.uid]
        jackCurrent = beyer.uid
    }

    /// The Mac's headphone jack: built in, and macOS names it for headphones.
    nonisolated static func isJack(_ device: OutputDevice) -> Bool {
        device.transport == .builtIn && device.name.lowercased().contains("headphone")
    }

    /// "BuiltInHeadphoneOutputDevice#3f2a…" → "BuiltInHeadphoneOutputDevice".
    nonisolated static func jackBase(_ uid: String) -> String { String(uid.split(separator: "#", maxSplits: 1).first ?? "") }

    func isJackBase(_ uid: String) -> Bool { jackOutputs.contains { Self.jackBase($0) == uid } }

    /// A profile for something plugged into the jack (not the jack itself).
    func isJackOutput(_ uid: String) -> Bool { jackOutputs.contains(uid) }

    /// The Mac's built-in speakers (not the headphone jack beside them): the ones the speaker EQ is for.
    func isSpeakers(_ device: OutputDevice) -> Bool { device.transport == .builtIn && !isJackOutput(device.uid) }
    /// The EQ the device in use plays with, for the level meter: Decibel's own while it runs, else the
    /// one in the Sony headphones or the GameHub (they keep theirs; ours mirrors it).
    func updateMeterEQ() {
        guard let d = device, !isSnapshot else { MeterEQ.set(nil); return }
        if softwareEQ.uid == d.uid, let g = softwareEQ.equalizer(for: d.uid).eq {
            MeterEQ.set(.init(frequencies: SoftwareEQ.frequencies, gains: g))
        } else if d.transport == .bluetooth, sony.supports(d.uid), let g = sony.equalizer.eq {
            MeterEQ.set(.init(frequencies: SonyHeadset.frequencies, gains: g))
        } else if GameHub.isGameHubAudio(name: d.name, transport: d.transport), let g = gameHub.equalizer.eq {
            MeterEQ.set(.init(frequencies: GameHub.eqPoints.map(Double.init), gains: g))
        } else {
            MeterEQ.set(nil)
        }
    }

    /// Has Decibel's own EQ (no EQ of its own Decibel can set).
    func hasSoftwareEQ(_ profile: DeviceProfile) -> Bool {
        SoftwareEQ.isFor(name: profile.name, transport: profile.transport,
                         speakers: profile.transport == .builtIn && !isJackOutput(profile.uid))
    }

    /// What's in the jack now: the one picked last, else the first.
    func currentJack(base: String) -> String {
        if let c = jackCurrent, jackOutputs.contains(c), Self.jackBase(c) == base { return c }
        return jackOutputs.first { Self.jackBase($0) == base } ?? base
    }

    /// The jack stands in as what's plugged into it; everything else is itself.
    fileprivate func jackStandIn(_ device: OutputDevice) -> OutputDevice {
        guard Self.isJack(device) else { return device }
        if !isJackBase(device.uid) { jackOutputs.append(device.uid) }   // first time: the jack's own profile
        return OutputDevice(id: device.id, uid: currentJack(base: device.uid), name: device.name, transport: device.transport)
    }

    /// The jack's outputs, most recently used first.
    func jackOutputs(base: String) -> [DeviceProfile] {
        jackOutputs.filter { Self.jackBase($0) == base }.compactMap { profiles[$0] }
    }

    /// Says what's in the jack now; if it's playing, Decibel logs to that one from here on.
    func chooseJack(_ uid: String) {
        guard jackOutputs.contains(uid) else { return }
        jackOutputs.removeAll { $0 == uid }
        jackOutputs.insert(uid, at: 0)
        jackCurrent = uid
        refreshConnected()
        if let d = device, Self.jackBase(d.uid) == Self.jackBase(uid), d.uid != uid {
            deviceChanged(OutputDeviceMonitor.defaultOutputDevice())
        }
    }

    /// Something new in the jack: a profile of its own, then its page to name it (and say if it's speakers).
    func newJackOutput(base: String) {
        let system = profiles[base]?.name ?? "External Headphones"
        let uid = base + "#" + UUID().uuidString.prefix(8).lowercased()
        var p = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: uid, name: system, transport: .builtIn))
        p.customName = "\(system) \(jackOutputs.filter { Self.jackBase($0) == base }.count + 1)"
        save(p)
        jackOutputs.append(uid)
        chooseJack(uid)
        page = .device(uid)
        openPanel?()
    }

    /// Can a click play through this one right now? (Connected and not already playing, or a jack
    /// profile while the jack has something in it.)
    /// A jack profile whose jack has something in it: could be the one plugged in, once picked.
    func jackPluggedIn(_ uid: String) -> Bool {
        isJackOutput(uid) && (systemConnected?.contains(Self.jackBase(uid)) ?? connectedUIDs.contains(uid))
    }

    func canSwitch(to uid: String) -> Bool {
        guard uid != device?.uid else { return false }
        if isJackOutput(uid) { return systemConnected?.contains(Self.jackBase(uid)) ?? false }
        return connectedUIDs.contains(uid)
    }

    /// Plays everything through this one, like picking it in Sound. False if macOS doesn't offer it.
    @discardableResult
    func useOutput(_ uid: String) -> Bool {
        let base = isJackOutput(uid) ? Self.jackBase(uid) : uid
        guard let output = OutputDeviceMonitor.selectableOutputs().first(where: { $0.uid == base }) else { return false }
        if isJackOutput(uid) { chooseJack(uid) }
        OutputDeviceMonitor.setDefaultOutput(output.id)
        return true
    }
}
