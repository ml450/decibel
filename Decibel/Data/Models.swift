import Foundation
import Observation

/// Default offsets the user set for single devices ("Save Offset", the dot on the wheel), in place of the kind's.
/// Observable, so the wheel's marker and the reset button follow a change.
@Observable
final class OffsetDefaults {
    static let shared = OffsetDefaults()
    /// Off for `--snapshot`, which shares the installed app's settings.
    @ObservationIgnored var persists = true

    /// By device UID.
    private(set) var custom: [String: Double]

    private init() {
        custom = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
        UserDefaults.standard.removeObject(forKey: "defaultOffsets")   // per kind, from 2.8 betas 19–20
    }

    /// Changed on another Mac (synced): read them again.
    func reload() {
        let d = UserDefaults.standard
        custom = d.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
        impedances = d.dictionary(forKey: "deviceImpedances") as? [String: Double] ?? [:]
        symbols = d.dictionary(forKey: "deviceSymbols") as? [String: String] ?? [:]
    }

    /// `nil` goes back to the kind's default.
    func set(_ value: Double?, for uid: String) {
        custom[uid] = value
        if persists { UserDefaults.standard.set(custom, forKey: Self.key) }
    }

    private static let key = "deviceDefaultOffsets"

    /// Wired headphones' impedance in Ω, by device UID, as picked on the device page.
    private(set) var impedances: [String: Double] = UserDefaults.standard.dictionary(forKey: "deviceImpedances") as? [String: Double] ?? [:]

    /// The picture picked for a device on its page, by device UID, in place of the one Decibel guesses.
    private(set) var symbols: [String: String] = UserDefaults.standard.dictionary(forKey: "deviceSymbols") as? [String: String] ?? [:]

    func setSymbol(_ symbol: String?, for uid: String) {
        symbols[uid] = symbol
        if persists { UserDefaults.standard.set(symbols, forKey: "deviceSymbols") }
    }

    func setImpedance(_ ohms: Double?, for uid: String) {
        impedances[uid] = ohms
        if persists { UserDefaults.standard.set(impedances, forKey: "deviceImpedances") }
    }
}

enum DeviceKind: String, CaseIterable, Identifiable {
    case macSpeakers, headphones, externalSpeakers

    var id: String { rawValue }

    var label: String {
        switch self {
        case .macSpeakers: L("Mac speakers")
        case .headphones: L("Headphones")
        case .externalSpeakers: L("External speakers")
        }
    }

    /// Estimated dB(A) SPL for a 0 dBFS signal at maximum volume. Typical mastered music sits about
    /// 15 dB below that, so speakers playing music at max land around 80 (MacBook, ~50 cm) and 85 dB.
    var defaultOffset: Double {
        switch self {
        case .macSpeakers: 95       // music at max ≈ 80 dB at ~50 cm
        case .headphones: 100       // AirPods / Sony WH-1000XM5 class, full scale at max
        case .externalSpeakers: 100 // music at max ≈ 85 dB
        }
    }

    /// Defaults from versions before 1.3, so uncalibrated profiles can be moved to the new ones.
    var previousDefaultOffset: Double {
        switch self {
        case .macSpeakers: 80
        case .headphones: 100
        case .externalSpeakers: 85
        }
    }

    var symbol: String {
        switch self {
        case .macSpeakers: "laptopcomputer"
        case .headphones: "headphones"
        case .externalSpeakers: "hifispeaker.fill"
        }
    }
}

struct DeviceProfile: Identifiable, Equatable {
    var uid: String
    var name: String
    var transport: Transport
    var kind: DeviceKind
    var offset: Double
    var calibrated: Bool
    /// The user's own name for it, shown instead of the system's (nil = the system's).
    var customName: String? = nil
    /// Left out of the Devices list (its listening still counts).
    var hidden = false

    var id: String { uid }

    var displayName: String { customName ?? name }
    /// Where reset goes and the wheel's dot sits: the default set for this device, else its kind's.
    var defaultOffset: Double { OffsetDefaults.shared.custom[uid] ?? modelDefault }

    /// The measured offset for this model when Decibel knows it, else its kind's.
    var modelDefault: Double {
        if takesImpedance, let ohms = OffsetDefaults.shared.impedances[uid] { return Self.jackOffset(ohms: ohms) }
        // The model is found in the device's own name, or in the one you gave it ("External
        // Headphones" renamed "Beyer DT 990 Pro 250 Ohm").
        return kind == .headphones ? Self.knownOffset(name: name) ?? customName.flatMap(Self.knownOffset) ?? kind.defaultOffset
                            : kind.defaultOffset
    }

    /// Headphones in the Mac's jack: their offset follows from their impedance.
    var takesImpedance: Bool { kind == .headphones && transport == .builtIn }

    /// The impedance picked for it; for a DT 990 PRO, the one its name says (250 Ω unless it says 80).
    var impedance: Double? {
        OffsetDefaults.shared.impedances[uid] ?? (isDT990 ? ([name, customName ?? ""].contains { $0.contains("80") } ? 80 : 250) : nil)
    }

    /// The impedances studio headphones most often come in, for the device page's menu (any other
    /// can be typed in).
    static let studioImpedances: [Double] = [48, 80, 250]

    /// dB SPL for 0 dBFS at full volume from the Mac's jack: up to 1.25 V rms below 150 Ω, 3 V from
    /// 150 Ω. A full-scale sine reads −3 dBFS in Decibel, hence +3. Sensitivity in dB/mW: Beyerdynamic's
    /// 96, about what studio headphones have. Rounded to the wheel's half-dB steps.
    static func jackOffset(ohms: Double, sensitivity: Double = 96) -> Double {
        let volts = ohms >= 150 ? 3.0 : 1.25
        let spl = sensitivity + 10 * log10(volts * volts / ohms * 1000) + 10 * log10(2)
        return (spl * 2).rounded() / 2
    }

    /// A Beyerdynamic DT 990 PRO, by its name or the one you gave it: comes as 80 or 250 Ω.
    var isDT990: Bool { kind == .headphones && [name, customName ?? ""].contains { $0.lowercased().contains("990") } }

    /// Headsets matched by ear against a Beyerdynamic DT 990 PRO 250 Ω (114.5 dB from its spec sheet on
    /// a Mac's headphone jack), with the Calibrate tab.
    static func knownOffset(name: String) -> Double? {
        let n = name.lowercased()
        if n.contains("bose qc ultra") || n.contains("quietcomfort ultra") { return 106 }
        if n.contains("arctis nova pro") { return 100 }
        // The over-ears, not the WF-1000XM5 earbuds.
        if n.contains("wh-1000xm5") || (n.contains("xm5") && !n.contains("wf")) { return 105 }
        // From the spec sheet on a Mac's jack; the 250 Ω unless the name says 80.
        if n.contains("dt 990") || n.contains("dt990") || n.contains("990 dt") {
            return n.contains("80") ? ReferenceHeadphones.dt990Pro80.offset : ReferenceHeadphones.dt990Pro250.offset
        }
        return nil
    }

    /// The pictures a device page's icon steps through: what's worn first, then what plays into the room.
    static let iconChoices = ["headphones", "earbuds", "hifispeaker.fill", "hifispeaker.2.fill", "homepod.fill",
                              "display", "tv", "laptopcomputer", "macmini.fill", "macstudio.fill", "desktopcomputer"]
    static let wornIcons: Set<String> = ["headphones", "earbuds"]

    var symbol: String {
        if let picked = OffsetDefaults.shared.symbols[uid] { return picked }
        let n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpodspro" }
        if n.contains("airpods") { return "airpods" }
        // The Sound menu's pictures: which Mac it is, and a screen for display audio.
        if kind == .macSpeakers {
            if n.contains("mac studio") { return "macstudio.fill" }
            if n.contains("mac mini") { return "macmini.fill" }
            if n.contains("mac pro") { return "macpro.gen3.fill" }
            if n.contains("imac") { return "desktopcomputer" }
        }
        if kind == .externalSpeakers, transport == .hdmi || transport == .displayPort || n.contains("display") {
            return "display"
        }
        return kind.symbol
    }

    static func automatic(for device: OutputDevice) -> DeviceProfile {
        let kind = guessKind(name: device.name, transport: device.transport)
        return DeviceProfile(uid: device.uid, name: device.name, transport: device.transport,
                             kind: kind, offset: kind == .headphones ? knownOffset(name: device.name) ?? kind.defaultOffset
                                                                      : kind.defaultOffset,
                             calibrated: false)
    }

    static func guessKind(name: String, transport: Transport) -> DeviceKind {
        let n = name.lowercased()
        let headphoneHints = ["airpods", "headphone", "headset", "earbuds", "buds", "beats", "powerbeats",
                              "wh-1000", "wf-1000", "xm3", "xm4", "xm5", "xm6", "quietcomfort", "bose qc",
                              "momentum", "sennheiser", "jabra", "earphone", "arctis"]
        if headphoneHints.contains(where: n.contains) { return .headphones }
        if transport == .builtIn { return .macSpeakers }
        return .externalSpeakers
    }
}

/// Energy accumulator: Leq = 10·log10(Σ t·10^(L/10) / Σ t).
struct LevelAccumulator {
    var seconds = 0.0
    var energy = 0.0

    mutating func add(db: Double, seconds s: Double = 1) {
        seconds += s
        energy += s * pow(10, db / 10)
    }

    mutating func add(seconds s: Double, energy e: Double) {
        seconds += s
        energy += e
    }

    var leq: Double? { seconds > 0 && energy > 0 ? 10 * log10(energy / seconds) : nil }
}

enum Dose {
    static let referenceDB = 80.0
    static let referenceSeconds = 40.0 * 3600
    static let exchangeRate = 3.0

    /// Fraction of the weekly allowance used by `seconds` at `db` dB(A).
    static func fraction(seconds: Double, db: Double) -> Double {
        seconds / (referenceSeconds * pow(2, (referenceDB - db) / exchangeRate))
    }
}

enum TimeRange: String, CaseIterable, Identifiable {
    case day = "D", week = "W", month = "M", sixMonths = "6M", year = "Y"

    var id: String { rawValue }

    /// D shows hours; every other range shows one bar per day.
    var bucket: Calendar.Component { self == .day ? .hour : .day }

    /// How far one scroll step moves this range.
    var step: (component: Calendar.Component, value: Int) {
        switch self {
        case .day: (.day, 1)
        case .week: (.weekOfYear, 1)
        case .month: (.month, 1)
        case .sixMonths: (.month, 6)
        case .year: (.year, 1)
        }
    }

    /// `offset` periods back (negative) from the one containing `now`.
    func interval(now: Date, offset: Int, calendar: Calendar = .current) -> DateInterval {
        let shifted = calendar.date(byAdding: step.component, value: step.value * offset, to: now) ?? now
        return interval(now: shifted, calendar: calendar)
    }

    func interval(now: Date, calendar: Calendar = .current) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        if self == .week {
            // Calendar week, Monday to Sunday (future days show as empty tracks).
            var monday = calendar
            monday.firstWeekday = 2
            let week = monday.dateInterval(of: .weekOfYear, for: now)!
            return DateInterval(start: week.start, end: week.end)
        }
        let end = calendar.date(byAdding: .day, value: 1, to: today)!
        let start: Date
        switch self {
        case .day, .week: start = today
        case .month: start = calendar.date(byAdding: .day, value: 1, to: calendar.date(byAdding: .month, value: -1, to: today)!)!
        case .sixMonths: start = calendar.date(byAdding: .day, value: 1, to: calendar.date(byAdding: .month, value: -6, to: today)!)!
        case .year: start = calendar.date(byAdding: .day, value: 1, to: calendar.date(byAdding: .year, value: -1, to: today)!)!
        }
        return DateInterval(start: start, end: end)
    }
}

struct Bucket: Identifiable {
    let start: Date
    let seconds: Double
    let avgDB: Double
    var id: Date { start }
}

struct DeviceUsage {
    let seconds: Double
    let avgDB: Double
}

struct RangeSummary {
    var interval: DateInterval
    var seconds: Double
    var avgDB: Double?
    var buckets: [Bucket]
    var devices: [String: DeviceUsage]
    /// Each bar's listening per device (the Devices list follows the hovered bar).
    var bucketDevices: [Date: [String: DeviceUsage]] = [:]

    static let empty = RangeSummary(interval: DateInterval(), seconds: 0, avgDB: nil, buckets: [], devices: [:])
}
