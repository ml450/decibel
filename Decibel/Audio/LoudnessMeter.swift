import Foundation

/// Programme loudness per ITU-R BS.1770-4 / EBU R128: K-weighted, 400 ms blocks with 75 % overlap,
/// absolute (−70 LUFS) and relative (−10 LU) gating, plus 4× oversampled true peak.
/// Measured on the digital signal, before the system volume.
final class LoudnessMeter {
    let sampleRate: Double
    /// Called on the audio queue every 100 ms.
    var onUpdate: ((LoudnessReading) -> Void)?

    private let template: [Biquad]
    private var filters: [[Biquad]] = []
    private var peakers: [TruePeakOversampler] = []
    private let hopFrames: Int
    private var hopSums: [Double] = []
    private var framesInHop = 0
    private var totalFrames = 0

    private var recentHops: [Double] = []        // last 30 × 100 ms (channel-summed mean squares)
    private var blocks: [Double] = []            // every 400 ms block, for the integrated value
    private var shortTermPowers: [Double] = []   // every 3 s window, for loudness range
    private var maxMomentary = -Double.infinity
    private var maxShortTerm = -Double.infinity
    private var range: Double?
    private var peak = 0.0
    private var integrated: Double?
    private var hopsSinceIntegrated = 0
    private var curve = LoudnessCurve()

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        self.hopFrames = max(1, Int((sampleRate / 10).rounded()))
        self.template = Self.kWeighting(sampleRate: sampleRate)
    }

    func process(frameCount: Int, channelCount: Int, sample: (Int, Int) -> Float) {
        guard frameCount > 0, channelCount > 0 else { return }
        if filters.count != channelCount {
            filters = Array(repeating: template, count: channelCount)
            peakers = Array(repeating: TruePeakOversampler(), count: channelCount)
            hopSums = Array(repeating: 0, count: channelCount)
        }
        for i in 0..<frameCount {
            for c in 0..<channelCount {
                let x = Double(sample(c, i))
                peak = max(peak, peakers[c].process(x))
                var y = x
                for k in 0..<filters[c].count { y = filters[c][k].process(y) }
                hopSums[c] += y * y
            }
            framesInHop += 1
            totalFrames += 1
            if framesInHop == hopFrames { finishHop() }
        }
    }

    private func finishHop() {
        // Channel weights are 1.0 for L/R (the only channels we capture).
        let power = hopSums.reduce(0, +) / Double(hopFrames)
        for c in hopSums.indices { hopSums[c] = 0 }
        framesInHop = 0

        recentHops.append(power)
        if recentHops.count > 30 { recentHops.removeFirst(recentHops.count - 30) }

        var momentary: Double?
        if recentHops.count >= 4 {
            let block = recentHops.suffix(4).reduce(0, +) / 4
            blocks.append(block)
            momentary = Self.lufs(block)
            maxMomentary = max(maxMomentary, momentary ?? -.infinity)
        }
        curve.add(momentary: momentary ?? -.infinity, hop: 0.1)
        var shortTerm: Double?
        if recentHops.count >= 30 {
            let power = recentHops.reduce(0, +) / 30
            shortTermPowers.append(power)
            shortTerm = Self.lufs(power)
            maxShortTerm = max(maxShortTerm, shortTerm ?? -.infinity)
        }

        hopsSinceIntegrated += 1
        if hopsSinceIntegrated >= 5 {
            hopsSinceIntegrated = 0
            integrated = Self.gatedLoudness(blocks)
            range = Self.loudnessRange(shortTermPowers)
        }

        onUpdate?(LoudnessReading(
            momentary: momentary.flatMap(Self.finite),
            shortTerm: shortTerm.flatMap(Self.finite),
            integrated: integrated,
            maxMomentary: Self.finite(maxMomentary),
            shortTermMax: Self.finite(maxShortTerm),
            range: range,
            truePeak: peak > 0 ? 20 * log10(peak) : nil,
            seconds: Double(totalFrames) / sampleRate,
            curve: curve))
    }

    /// Final value right now (also used by the self-test).
    var integratedNow: Double? { Self.gatedLoudness(blocks) }
    var truePeakNow: Double? { peak > 0 ? 20 * log10(peak) : nil }
    var rangeNow: Double? { Self.loudnessRange(shortTermPowers) }
    var shortTermMaxNow: Double? { Self.finite(maxShortTerm) }
    var secondsNow: Double { Double(totalFrames) / sampleRate }
    var curveNow: LoudnessCurve { curve }

    // MARK: Maths

    static func lufs(_ power: Double) -> Double { power > 0 ? -0.691 + 10 * log10(power) : -.infinity }

    private static func finite(_ v: Double) -> Double? { v.isFinite ? v : nil }

    static func gatedLoudness(_ blocks: [Double]) -> Double? {
        let absolute = blocks.filter { lufs($0) > -70 }
        guard !absolute.isEmpty else { return nil }
        let relativeGate = lufs(absolute.reduce(0, +) / Double(absolute.count)) - 10
        let gated = absolute.filter { lufs($0) > relativeGate }
        guard !gated.isEmpty else { return nil }
        return lufs(gated.reduce(0, +) / Double(gated.count))
    }

    /// Loudness range (EBU Tech 3342): spread between the 10th and 95th percentile of the
    /// short-term loudness, after a −70 LUFS absolute and −20 LU relative gate.
    static func loudnessRange(_ shortTerm: [Double]) -> Double? {
        let absolute = shortTerm.filter { lufs($0) > -70 }
        guard absolute.count >= 2 else { return nil }
        let relativeGate = lufs(absolute.reduce(0, +) / Double(absolute.count)) - 20
        let values = absolute.map(lufs).filter { $0 > relativeGate }.sorted()
        guard values.count >= 2 else { return nil }
        func percentile(_ p: Double) -> Double { values[min(values.count - 1, Int((p * Double(values.count - 1)).rounded()))] }
        return percentile(0.95) - percentile(0.10)
    }

    /// BS.1770 K-weighting (high shelf + RLB high-pass), derived for any sample rate.
    static func kWeighting(sampleRate fs: Double) -> [Biquad] {
        var f0 = 1681.974450955533, q = 0.7071752369554196
        let gain = 3.999843853973347
        var k = tan(Double.pi * f0 / fs)
        let vh = pow(10, gain / 20), vb = pow(vh, 0.4996667741545416)
        var a0 = 1 + k / q + k * k
        let shelf = Biquad(b0: (vh + vb * k / q + k * k) / a0, b1: 2 * (k * k - vh) / a0,
                           b2: (vh - vb * k / q + k * k) / a0, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        f0 = 38.13547087602444; q = 0.5003270373238773
        k = tan(Double.pi * f0 / fs)
        a0 = 1 + k / q + k * k
        let highPass = Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
        return [shelf, highPass]
    }
}

/// Momentary loudness over time: the loudest 400 ms block in each slot. Slots start half a second wide and
/// double (pairs merged) whenever there would be more than `maxPoints`, so an hour costs no more than a minute.
struct LoudnessCurve: Equatable {
    static let maxPoints = 1200
    private(set) var interval: Double = 0.5
    /// LUFS per slot; −∞ for silence (or before the first 400 ms).
    private(set) var values: [Float] = []
    private var partial: Float = -.infinity
    private var partialTime: Double = 0

    /// Equal when they'd draw the same (the slot being filled doesn't count).
    static func == (a: LoudnessCurve, b: LoudnessCurve) -> Bool { a.interval == b.interval && a.values == b.values }

    var isEmpty: Bool { values.isEmpty }
    var duration: Double { Double(values.count) * interval }

    init() {}

    init(interval: Double, values: [Float]) {
        self.interval = interval
        self.values = values
    }

    mutating func add(momentary: Double, hop: Double) {
        partial = max(partial, Float(momentary))
        partialTime += hop
        guard partialTime >= interval - 1e-6 else { return }
        values.append(partial)
        partial = -.infinity
        partialTime = 0
        if values.count > Self.maxPoints {
            values = stride(from: 0, to: values.count, by: 2).map { i in
                i + 1 < values.count ? max(values[i], values[i + 1]) : values[i]
            }
            interval *= 2
        }
    }

    /// The loudest slot: when, and how loud.
    var loudest: (time: Double, lufs: Double)? {
        guard let i = values.indices.max(by: { values[$0] < values[$1] }), values[i].isFinite else { return nil }
        return (Double(i) * interval, Double(values[i]))
    }

    // MARK: Storage

    /// "interval;base64 of little-endian Float32s".
    var encoded: String {
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        return "\(interval);\(data.base64EncodedString())"
    }

    init?(encoded: String) {
        let parts = encoded.split(separator: ";", maxSplits: 1)
        guard parts.count == 2, let interval = Double(parts[0]), interval > 0,
              let data = Data(base64Encoded: String(parts[1])) else { return nil }
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        self.init(interval: interval, values: values)
    }
}

/// A finished (or paused) measurement, kept in the history.
struct LoudnessEntry: Equatable, Identifiable {
    var id: Int64?
    var started: Date
    /// The song playing when it was measured ("Title – Artist"), else the source ("All apps", "DaVinci Resolve").
    var title: String
    var source: String?
    var integrated: Double
    var truePeak: Double?
    var range: Double?
    var seconds: Double
    var target: Double
    var hidden = false
    /// Saved from 5.0 on; older ones have none.
    var curve: LoudnessCurve? = nil
}

struct LoudnessReading: Equatable {
    var momentary: Double?
    var shortTerm: Double?
    var integrated: Double?
    var maxMomentary: Double?
    var shortTermMax: Double? = nil
    var range: Double? = nil
    var truePeak: Double?
    var seconds: Double
    /// Loudness over time, for the timeline.
    var curve: LoudnessCurve? = nil

    static let empty = LoudnessReading(seconds: 0)
}

/// 4× oversampling interpolator (48-tap windowed sinc) for true-peak detection.
struct TruePeakOversampler {
    private static let factor = 4
    private static let tapsPerPhase = 12
    private static let taps: [Double] = {
        let n = factor * tapsPerPhase
        let centre = Double(n - 1) / 2
        var h = (0..<n).map { i -> Double in
            let t = (Double(i) - centre) / Double(factor)
            let sinc = t == 0 ? 1 : sin(Double.pi * t) / (Double.pi * t)
            let w = 0.42 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))
                + 0.08 * cos(4 * Double.pi * Double(i) / Double(n - 1))   // Blackman
            return sinc * w
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 * Double(factor) / sum }
        return h
    }()

    private var history = [Double](repeating: 0, count: tapsPerPhase)
    private var position = 0

    /// Largest absolute value among the input sample and its 4 interpolated neighbours.
    mutating func process(_ x: Double) -> Double {
        history[position] = x
        var m = abs(x)
        for phase in 0..<Self.factor {
            var acc = 0.0
            for k in 0..<Self.tapsPerPhase {
                acc += Self.taps[phase + Self.factor * k] * history[(position - k + Self.tapsPerPhase) % Self.tapsPerPhase]
            }
            m = max(m, abs(acc))
        }
        position = (position + 1) % Self.tapsPerPhase
        return m
    }
}

/// A named loudness target the user created ("Podcast −16").
struct CustomLoudnessTarget: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var lufs: Double

    var displayName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? "Custom" : name }
}

/// Delivery targets for the loudness meter: two built-ins plus the user's own.
enum LoudnessTarget: Hashable {
    case social, broadcast, custom(CustomLoudnessTarget)

    static let builtIn: [LoudnessTarget] = [.social, .broadcast]

    var lufs: Double {
        switch self {
        case .social: -14
        case .broadcast: -23
        case .custom(let t): t.lufs
        }
    }

    var title: String {
        switch self {
        case .social: "Social media"
        case .broadcast: "Broadcast"
        case .custom(let t): t.displayName
        }
    }

    /// "−14 LUFS", shown greyed after the title.
    var value: String { "\(LoudnessTarget.format(lufs)) LUFS" }

    /// Menu item text.
    var label: String { "\(title)   \(value)" }

    /// Follows "N LU louder than …" in the verdict.
    var tooLoudNote: String {
        switch self {
        case .social: " " + L("YouTube and the others will turn it down.")
        case .broadcast: " " + L("Too loud for broadcast.")
        case .custom: ""
        }
    }

    /// −14 LUFS, the one Decibel starts with and the reset arrow goes back to.
    var isDefault: Bool { self == .social }

    /// "−14", "−16.5"
    static func format(_ v: Double) -> String {
        (v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.1f", v)).replacingOccurrences(of: "-", with: "−")
    }

    // Stored as "social", "broadcast" or "custom:<id>" ("youtube" was the old name for social).
    var storageKey: String {
        switch self {
        case .social: "social"
        case .broadcast: "broadcast"
        case .custom(let t): "custom:\(t.id.uuidString)"
        }
    }

    init(storageKey: String?, customs: [CustomLoudnessTarget]) {
        switch storageKey {
        case "broadcast": self = .broadcast
        case let key? where key.hasPrefix("custom:"):
            let rest = String(key.dropFirst(7))
            let id = UUID(uuidString: rest)
            let match = customs.first { $0.id == id }
                ?? Double(rest).flatMap { value in customs.first { $0.lufs == value } }   // older "custom:-17.0"
            self = match.map { .custom($0) } ?? .social
        default: self = .social
        }
    }
}

/// Lets a capture feed a loudness measurement that the app starts, pauses and resets from the main thread.
final class LoudnessFeed {
    /// Called on the audio queue every 100 ms while measuring.
    var onUpdate: ((LoudnessReading) -> Void)?

    private let lock = NSLock()
    private var enabled = false
    private var resetRequested = false
    private var meter: LoudnessMeter?   // audio queue only

    /// Starts (or resumes) measuring; `reset` throws away what was measured so far.
    func start(reset: Bool) {
        lock.lock(); enabled = true; if reset { resetRequested = true }; lock.unlock()
    }

    /// Pauses; the measurement so far is kept until the next reset.
    func pause() {
        lock.lock(); enabled = false; lock.unlock()
    }

    func reset() {
        lock.lock(); resetRequested = true; lock.unlock()
    }

    /// Audio queue: forward the same samples the level meter sees.
    func feed(sampleRate: Double, frameCount: Int, channelCount: Int, sample: (Int, Int) -> Float) {
        lock.lock()
        let on = enabled, reset = resetRequested
        if on { resetRequested = false }
        lock.unlock()
        guard on else { return }
        if reset || meter?.sampleRate != sampleRate {
            let m = LoudnessMeter(sampleRate: sampleRate)
            m.onUpdate = { [weak self] reading in self?.onUpdate?(reading) }
            meter = m
        }
        meter?.process(frameCount: frameCount, channelCount: channelCount, sample: sample)
    }
}
