import CoreAudio
import Foundation
import os

/// An EQ for outputs that have none Decibel can reach (the Mac's speakers, AirPods, Bose headphones):
/// every other app's sound is taken with a muting process tap, run through six filters and played on the
/// device. One curve per device, and it runs only while the device in use has a curve that isn't flat, so
/// a flat EQ costs nothing and adds no delay. Needs the same "System Audio Recording" permission the
/// level meter uses. If Decibel quits or crashes, macOS drops the tap and the sound is back as it was.
@MainActor
final class SoftwareEQ {
    /// Spotify's six points.
    nonisolated static let frequencies: [Double] = [60, 150, 400, 1000, 2400, 15000]
    /// Settings prefix: "softEQ.<device uid>EQ" and the rest of Equalizer's keys.
    nonisolated static let keyPrefix = "softEQ."

    /// Called when a device's curve, changed before the Mac last slept, reaches it again.
    var onRestored: ((String, Date) -> Void)?
    /// Called when a curve changes or the EQ starts or stops.
    var onChange: (() -> Void)?

    private var equalizers: [String: Equalizer] = [:]
    /// The device it plays on while it runs.
    private(set) var uid: String?
    private var target: (uid: String, id: AudioDeviceID)?
    private var engine: Engine?

    /// The Mac's speakers, AirPods, Bose: no EQ of their own that Decibel can set.
    nonisolated static func isFor(name: String, transport: Transport, speakers: Bool) -> Bool {
        if speakers { return true }
        let n = name.lowercased()
        return transport == .bluetooth
            && (n.contains("airpods") || n.contains("bose") || n.contains("quietcomfort") || n.hasPrefix("qc "))
    }

    /// Its curve changed on another Mac: read it again, and use it now if that device is playing.
    func reload(_ uid: String) {
        equalizers[uid] = nil
        if target?.uid == uid { equalizer(for: uid).resend() }
        apply()
        onChange?()
    }

    func equalizer(for uid: String) -> Equalizer {
        if let eq = equalizers[uid] { return eq }
        let eq = Equalizer(key: Self.keyPrefix + uid, labels: ["60", "150", "400", "1k", "2.4k", "15k"],
                           range: -12...12, step: 0.5, presets: [])
        eq.send = { [weak self] _ in self?.apply() }
        eq.onRestored = { [weak self] at in self?.onRestored?(uid, at) }
        eq.onCurve = { [weak self] in self?.onChange?() }
        equalizers[uid] = eq
        return eq
    }

    /// The output now playing: the EQ follows it while it's one this is for.
    func follow(_ device: OutputDevice?, applies: Bool) {
        let next = applies ? device.map { ($0.uid, $0.id) } : nil
        guard next?.0 != target?.uid || next?.1 != target?.id else { return }
        target = next
        stopEngine()
        if let next { equalizer(for: next.0).resend() }   // sends, and notes a curve kept from before
        apply()
    }

    private func apply() {
        guard let target, let gains = equalizers[target.uid]?.eq, gains.contains(where: { abs($0) >= 0.05 }) else {
            stopEngine(); return
        }
        defer { onChange?() }
        if let engine, engine.deviceUID == target.uid { engine.set(gains: gains); return }
        stopEngine()
        guard #available(macOS 14.2, *) else { return }
        let engine = Engine(deviceUID: target.uid)
        engine.set(gains: gains)
        do {
            try engine.start()
            self.engine = engine
            uid = target.uid
            log.info("Software EQ on")
        } catch {
            log.error("Software EQ: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopEngine() {
        guard let engine else { return }
        defer { onChange?() }
        engine.stop()
        self.engine = nil
        uid = nil
        log.info("Software EQ off")
    }
}

// MARK: - Engine

extension SoftwareEQ {
    /// The tap, the aggregate device around it and the speakers, and the filters in between.
    final class Engine: @unchecked Sendable {
        let deviceUID: String
        private var tapID = AudioObjectID(kAudioObjectUnknown)
        private var aggregateID = AudioObjectID(kAudioObjectUnknown)
        private var procID: AudioDeviceIOProcID?
        private let queue = DispatchQueue(label: "decibel.speakereq", qos: .userInteractive)

        /// The filters for a curve, and the headroom it needs: half the biggest boost comes off the top
        /// first, and a soft knee catches what's left, so a boost can't clip.
        struct Design: Sendable {
            var bands: [EQFilter.Coefficients]
            var preGain: Float
        }

        /// A new design from the main thread; the audio thread picks it up between buffers.
        private let pending = OSAllocatedUnfairLock<Design?>(initialState: nil)
        private var targetGains: [Double] = []
        private var sampleRate: Double = 48_000
        // Audio thread only.
        private var design: Design?
        /// Per channel, per band.
        private var filters: [[EQFilter]] = []

        init(deviceUID: String) { self.deviceUID = deviceUID }

        func set(gains: [Double]) {
            targetGains = gains
            pending.withLock { $0 = Self.design(gains, sampleRate: sampleRate) }
        }

        @available(macOS 14.2, *)
        func start() throws {
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObject().map { [$0] } ?? [])
            description.uuid = UUID()
            description.name = "Decibel EQ"
            description.isPrivate = true
            description.muteBehavior = .mutedWhenTapped   // the original goes silent; what we play replaces it

            var tap = AudioObjectID(kAudioObjectUnknown)
            try check(AudioHardwareCreateProcessTap(description, &tap), "Creating the EQ tap")
            tapID = tap
            do {
                let aggregate: [String: Any] = [
                    kAudioAggregateDeviceNameKey: "Decibel EQ",
                    kAudioAggregateDeviceUIDKey: "local.decibel.eq.\(UUID().uuidString)",
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceIsStackedKey: false,
                    kAudioAggregateDeviceTapAutoStartKey: true,
                    kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
                    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
                    kAudioAggregateDeviceTapListKey: [[
                        kAudioSubTapUIDKey: description.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true,
                    ]],
                ]
                var device = AudioObjectID(kAudioObjectUnknown)
                try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "Creating the EQ device")
                aggregateID = device

                if let rate: Float64 = CA.get(device, CA.address(kAudioDevicePropertyNominalSampleRate)), rate > 0 {
                    sampleRate = rate
                }
                pending.withLock { $0 = Self.design(targetGains, sampleRate: sampleRate) }

                var proc: AudioDeviceIOProcID?
                try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { [weak self] _, input, _, output, _ in
                    self?.render(input, output)
                }, "Creating the EQ callback")
                procID = proc
                try check(AudioDeviceStart(device, proc), "Starting the EQ")
            } catch {
                stop()
                throw error
            }
        }

        func stop() {
            if let procID, aggregateID != kAudioObjectUnknown {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            procID = nil
            if aggregateID != kAudioObjectUnknown {
                AudioHardwareDestroyAggregateDevice(aggregateID)
                aggregateID = AudioObjectID(kAudioObjectUnknown)
            }
            if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
                tapID = AudioObjectID(kAudioObjectUnknown)
            }
        }

        // MARK: Audio thread

        private func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
            if let next = pending.withLockIfAvailable({ state -> Design? in
                defer { state = nil }
                return state
            }) ?? nil {
                design = next
                if filters.first?.count == next.bands.count {
                    for c in filters.indices { for b in filters[c].indices { filters[c][b].coefficients = next.bands[b] } }
                } else {
                    filters = []
                }
            }
            guard let design else { return }

            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outList = UnsafeMutableAudioBufferListPointer(output)
            // Silence first, so any channel we don't fill stays quiet.
            for buf in outList { if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) } }
            guard let first = inList.first, first.mData != nil else { return }

            let inInterleaved = inList.count == 1
            let inCh = inInterleaved ? max(1, Int(first.mNumberChannels)) : inList.count
            let frames = inInterleaved
                ? Int(first.mDataByteSize) / 4 / inCh
                : (inList.map { Int($0.mDataByteSize) / 4 }.min() ?? 0)

            // Output layout: one interleaved buffer, or one buffer per channel.
            let outInterleaved = outList.count == 1
            let outCh = outInterleaved ? Int(outList.first?.mNumberChannels ?? 0) : outList.count
            guard outCh > 0, frames > 0 else { return }
            let outFrames = outInterleaved
                ? Int(outList[0].mDataByteSize) / 4 / outCh
                : (outList.map { Int($0.mDataByteSize) / 4 }.min() ?? 0)
            let n = min(frames, outFrames)

            if filters.count != inCh {
                filters = (0..<inCh).map { _ in design.bands.map { EQFilter(coefficients: $0) } }
            }

            for c in 0..<inCh {
                for i in 0..<n {
                    var x: Float
                    if inInterleaved {
                        x = first.mData!.assumingMemoryBound(to: Float.self)[i * inCh + c]
                    } else {
                        x = inList[c].mData!.assumingMemoryBound(to: Float.self)[i]
                    }
                    x *= design.preGain
                    if c < filters.count {
                        for b in filters[c].indices { x = filters[c][b].process(x) }
                    }
                    x = Self.softClip(x)
                    // Stereo to the first two outputs; more speakers than that get the nearest side.
                    var o = c
                    while o < outCh {
                        if outInterleaved {
                            outList[0].mData!.assumingMemoryBound(to: Float.self)[i * outCh + o] = x
                        } else {
                            outList[o].mData!.assumingMemoryBound(to: Float.self)[i] = x
                        }
                        o += inCh
                    }
                }
            }
        }

        /// Linear up to 0.9, then bends smoothly towards 1 instead of clipping.
        @inline(__always) private static func softClip(_ x: Float) -> Float {
            let a = abs(x)
            guard a > 0.9 else { return x }
            let over = (a - 0.9) / 0.1
            let y = 0.9 + 0.1 * (over / (1 + over))
            return x < 0 ? -y : y
        }

        // MARK: Design

        static func design(_ gains: [Double], sampleRate: Double) -> Design {
            let boost = max(0, gains.max() ?? 0)
            return Design(bands: bands(gains, sampleRate: sampleRate), preGain: Float(pow(10, -boost * 0.5 / 20)))
        }

        static func bands(_ gains: [Double], sampleRate: Double) -> [EQFilter.Coefficients] {
            EQFilter.curve(gains, frequencies: SoftwareEQ.frequencies, rate: sampleRate)
        }

        private func check(_ status: OSStatus, _ step: String) throws {
            guard status == noErr else { throw SystemAudioTapError(step: step, status: status) }
        }

        private static func ownProcessObject() -> AudioObjectID? {
            var address = CA.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
            var pid = getpid()
            var object = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                    UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
            return status == noErr && object != kAudioObjectUnknown ? object : nil
        }
    }
}

struct SystemAudioTapError: LocalizedError {
    let step: String
    let status: OSStatus
    var errorDescription: String? { "\(step) failed (OSStatus \(status))." }
}

/// One second-order filter (RBJ cookbook), transposed direct form II.
struct EQFilter {
    struct Coefficients: Sendable { var b0, b1, b2, a1, a2: Float }
    var coefficients: Coefficients
    private var z1: Float = 0
    private var z2: Float = 0

    init(coefficients: Coefficients) { self.coefficients = coefficients }

    @inline(__always) mutating func process(_ x: Float) -> Float {
        let c = coefficients
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        return y
    }

    /// The filter's gain in dB at a frequency (for the self-test).
    static func response(_ c: Coefficients, at f: Double, rate: Double) -> Double {
        let w = 2 * Double.pi * f / rate
        func mag(_ a: Double, _ b: Double, _ c2: Double) -> (Double, Double) {
            (a + b * cos(-w) + c2 * cos(-2 * w), b * sin(-w) + c2 * sin(-2 * w))
        }
        let num = mag(Double(c.b0), Double(c.b1), Double(c.b2))
        let den = mag(1, Double(c.a1), Double(c.a2))
        let h = sqrt(num.0 * num.0 + num.1 * num.1) / sqrt(den.0 * den.0 + den.1 * den.1)
        return 20 * log10(h)
    }

    /// Six points as filters: a low shelf at the bottom one, a high shelf at the top one, peaks between.
    static func curve(_ gains: [Double], frequencies f: [Double], rate: Double) -> [Coefficients] {
        gains.indices.compactMap { i in
            guard i < f.count else { return nil }
            let g = gains[i]
            if i == 0 { return lowShelf(f[i], gain: g, rate: rate) }
            if i == gains.count - 1 { return highShelf(f[i], gain: g, rate: rate) }
            return peak(f[i], gain: g, q: 1.0, rate: rate)
        }
    }

    static func peak(_ f: Double, gain: Double, q: Double, rate: Double) -> Coefficients {
        let a = pow(10, gain / 40), w = 2 * Double.pi * f / rate, alpha = sin(w) / (2 * q)
        let a0 = 1 + alpha / a
        return norm(b0: 1 + alpha * a, b1: -2 * cos(w), b2: 1 - alpha * a, a0: a0, a1: -2 * cos(w), a2: 1 - alpha / a)
    }

    static func lowShelf(_ f: Double, gain: Double, rate: Double) -> Coefficients {
        let a = pow(10, gain / 40), w = 2 * Double.pi * f / rate, cw = cos(w)
        let alpha = sin(w) / 2 * sqrt(2)   // shelf slope 1
        let s = 2 * sqrt(a) * alpha
        return norm(b0: a * ((a + 1) - (a - 1) * cw + s), b1: 2 * a * ((a - 1) - (a + 1) * cw),
                    b2: a * ((a + 1) - (a - 1) * cw - s), a0: (a + 1) + (a - 1) * cw + s,
                    a1: -2 * ((a - 1) + (a + 1) * cw), a2: (a + 1) + (a - 1) * cw - s)
    }

    static func highShelf(_ f: Double, gain: Double, rate: Double) -> Coefficients {
        let a = pow(10, gain / 40), w = 2 * Double.pi * min(f, rate * 0.45) / rate, cw = cos(w)
        let alpha = sin(w) / 2 * sqrt(2)
        let s = 2 * sqrt(a) * alpha
        return norm(b0: a * ((a + 1) + (a - 1) * cw + s), b1: -2 * a * ((a - 1) + (a + 1) * cw),
                    b2: a * ((a + 1) + (a - 1) * cw - s), a0: (a + 1) - (a - 1) * cw + s,
                    a1: 2 * ((a - 1) - (a + 1) * cw), a2: (a + 1) - (a - 1) * cw - s)
    }

    private static func norm(b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double) -> Coefficients {
        Coefficients(b0: Float(b0 / a0), b1: Float(b1 / a0), b2: Float(b2 / a0), a1: Float(a1 / a0), a2: Float(a2 / a0))
    }
}


/// The EQ the device in use plays with (Decibel's own, the Sony's, the GameHub's), for the level meter:
/// it hears the sound the way it comes out, so a bass boost shows in the dB as it does to the ear
/// (A-weighted, so less than the boost itself). nil when there's none or it's flat.
enum MeterEQ {
    struct Curve: Sendable, Equatable {
        var frequencies: [Double]
        var gains: [Double]
    }

    private static let state = OSAllocatedUnfairLock<(curve: Curve?, version: Int)>(initialState: (nil, 0))

    static func set(_ curve: Curve?) {
        let curve = curve.flatMap { c in c.gains.contains { abs($0) >= 0.05 } ? c : nil }
        state.withLock { s in
            guard s.curve != curve else { return }
            s.curve = curve
            s.version += 1
        }
    }

    static func current() -> (curve: Curve?, version: Int) { state.withLock { ($0.curve, $0.version) } }
}
