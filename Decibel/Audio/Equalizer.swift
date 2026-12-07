import AppKit
import Observation

/// Six points you drag, presets, and curves you saved: the same for every device that has an EQ of its
/// own (the Arctis GameHub, Sony headphones). The device decides what the points mean and sends the curve.
@MainActor @Observable
final class Equalizer {
    /// What's under each point ("60", "1k", "Bass").
    let labels: [String]
    let range: ClosedRange<Double>
    /// Half a dB for the GameHub, whole ones for Sony.
    let step: Double
    let presets: [(name: String, gains: [Double])]
    /// Called a moment after the last change, so a drag is one write, not dozens.
    @ObservationIgnored var send: (([Double]) -> Void)?
    /// Called when a curve changed before the Mac last slept or started reaches the device: a "your EQ
    /// from yesterday is still on" note, once per change. Gets when it was changed.
    @ObservationIgnored var onRestored: ((Date) -> Void)?
    /// Called whenever the curve changes (a drag, a preset, the device's own read back), right away:
    /// the level meter hears it the way the device plays it.
    @ObservationIgnored var onCurve: (() -> Void)?

    /// When the Mac last woke or started up (not when Decibel started: an update relaunches it).
    private static var awake: Date = {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return Date() }
        return Date(timeIntervalSince1970: TimeInterval(boot.tv_sec))
    }()
    private static let wakeWatch: NSObjectProtocol = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in awake = Date() }

    /// dB per point, half-dB steps; nil until set here (the device keeps whatever it had).
    private(set) var eq: [Double]?
    /// The preset picked, by name; nil is Manual, your own curve.
    private(set) var preset: String?
    /// Your own curve, kept while a preset is on so Manual brings it back.
    private(set) var manual: [Double]?
    /// Curves you saved, by name, in the order saved.
    private(set) var saved: [(name: String, gains: [Double])] = []

    @ObservationIgnored private let key: String
    @ObservationIgnored private let read: ([Double]?) -> [Double]?
    @ObservationIgnored private var work: DispatchWorkItem?

    /// `key` prefixes the settings ("gameHub" → gameHubEQ, gameHubEQPreset, gameHubEQManual, gameHubEQSaved).
    /// `read` turns a stored curve into this many points (older ones had another shape), or nil.
    init(key: String, labels: [String], range: ClosedRange<Double> = -10...10, step: Double = 0.5,
         presets: [(name: String, gains: [Double])], read: (([Double]?) -> [Double]?)? = nil) {
        self.key = key
        self.labels = labels
        self.range = range
        self.step = step
        self.presets = presets
        let count = labels.count
        let read = read ?? { $0?.count == count ? $0 : nil }
        self.read = read
        _ = Self.wakeWatch
        let d = UserDefaults.standard
        eq = read(d.array(forKey: key + "EQ") as? [Double])
        preset = d.string(forKey: key + "EQPreset")
        manual = read(d.array(forKey: key + "EQManual") as? [Double])
        saved = (d.array(forKey: key + "EQSaved") as? [[String: Any]] ?? []).compactMap { e in
            guard let name = e["name"] as? String, let gains = read(e["gains"] as? [Double]) else { return nil }
            return (name, gains)
        }
    }

    /// The settings it keeps, for DecibelStore's kept settings.
    nonisolated static func keys(_ key: String) -> [String] { ["EQ", "EQPreset", "EQManual", "EQSaved"].map { key + $0 } }

    var flat: [Double] { [Double](repeating: 0, count: labels.count) }

    private func storeSaved() {
        UserDefaults.standard.set(saved.map { ["name": $0.name, "gains": $0.gains] as [String: Any] }, forKey: key + "EQSaved")
    }

    /// Saves what's playing under a name (replacing one of that name) and picks it.
    func save(named raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let eq else { return }
        if let i = saved.firstIndex(where: { $0.name == name }) { saved[i].gains = eq } else { saved.append((name, eq)) }
        storeSaved()
        preset = name
        UserDefaults.standard.set(name, forKey: key + "EQPreset")
    }

    /// Forgets a saved curve; if it was on, back to Manual.
    func delete(named name: String) {
        saved.removeAll { $0.name == name }
        storeSaved()
        if preset == name { choose(nil) }
    }

    func isSaved(_ name: String) -> Bool { saved.contains { $0.name == name } }

    /// Picks a preset (saved or built in), or Manual (nil): your own curve as you left it.
    func choose(_ name: String?) {
        preset = name
        UserDefaults.standard.set(name, forKey: key + "EQPreset")
        changed()
        set(name.flatMap { n in (saved + presets).first { $0.name == n }?.gains } ?? manual ?? flat)
    }

    /// Your own curve: a drag starts from what's playing, so moving one point of a preset keeps the rest.
    func setManual(_ gains: [Double]) {
        if preset != nil {
            preset = nil
            UserDefaults.standard.removeObject(forKey: key + "EQPreset")
        }
        manual = gains
        UserDefaults.standard.set(gains, forKey: key + "EQManual")
        changed()
        set(gains)
    }

    /// The device's own curve (set elsewhere, or read back): shown and kept as Manual, not sent back.
    func adopt(_ gains: [Double]) {
        guard gains.count == labels.count, gains != eq else { return }
        eq = gains
        manual = gains
        preset = nil
        let d = UserDefaults.standard
        d.set(gains, forKey: key + "EQ"); d.set(gains, forKey: key + "EQManual"); d.removeObject(forKey: key + "EQPreset")
        onCurve?()
    }

    /// Remembers the curve as drawn (so a drag is smooth) and sends it a moment after the last change,
    /// rounded to the device's own steps.
    func set(_ gains: [Double]) {
        let gains = gains.map { min(range.upperBound, max(range.lowerBound, $0)) }
        guard gains.count == labels.count else { return }
        eq = gains
        UserDefaults.standard.set(gains, forKey: key + "EQ")
        onCurve?()
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, let eq = self.eq else { return }
            self.send?(self.stepped(eq))
        }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    private func changed() { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key + "EQChanged") }

    /// Sends the curve again (the device was away, or forgets it). If it was changed before the Mac last
    /// slept or started, and isn't flat, says so once.
    func resend() {
        guard let eq else { return }
        send?(stepped(eq))
        let d = UserDefaults.standard
        let at = d.double(forKey: key + "EQChanged")
        guard at > 0, at < Self.awake.timeIntervalSince1970, d.double(forKey: key + "EQAnnounced") != at,
              eq.contains(where: { $0 != 0 }) else { return }
        d.set(at, forKey: key + "EQAnnounced")
        onRestored?(Date(timeIntervalSince1970: at))
    }

    /// What the device can take: half a dB (GameHub) or whole ones (Sony).
    func stepped(_ gains: [Double]) -> [Double] { gains.map { ($0 / step).rounded() * step } }

    /// For snapshots: a curve shown, nothing stored or sent.
    func show(_ gains: [Double]) { eq = gains }
}
