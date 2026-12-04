import AVFoundation
import CoreAudio
import Foundation

/// Wired headphones whose loudness follows from the maker's figures and the Mac's headphone jack, so their
/// offset can be worked out rather than guessed. They then serve as the reference other headsets are
/// matched against by ear (MatchPlayer).
enum ReferenceHeadphones: String, CaseIterable, Identifiable, Codable {
    case dt990Pro250, dt990Pro80

    var id: String { rawValue }

    var name: String {
        switch self {
        case .dt990Pro250: "Beyerdynamic DT 990 PRO, 250 Ω"
        case .dt990Pro80: "Beyerdynamic DT 990 PRO, 80 Ω"
        }
    }

    /// "DT 990 PRO · 250 Ω", for the tile's menu.
    var shortName: String { "DT 990 PRO · \(Int(impedance)) Ω" }

    /// dB SPL at 1 mW (Beyerdynamic: 96 dB for the DT 990 PRO, both versions).
    var sensitivity: Double { 96 }

    var impedance: Double {
        switch self {
        case .dt990Pro250: 250
        case .dt990Pro80: 80
        }
    }

    /// Apple's headphone jack (Mac Studio, MacBook Pro 2021 and later, …) senses the load: up to 1.25 V rms
    /// below 150 Ω, 3 V rms from 150 Ω to 1 kΩ.
    var jackVolts: Double { impedance >= 150 ? 3 : 1.25 }

    /// Decibel's offset: dB SPL for 0 dBFS at full volume. A full-scale sine drives the jack to its rated
    /// voltage; Decibel's dBFS is mean square against a square wave, so that sine reads −3 dBFS, hence +3.
    var offset: Double {
        let milliwatts = jackVolts * jackVolts / impedance * 1000
        let spl = sensitivity + 10 * log10(milliwatts) + 10 * log10(2)
        return (spl * 2).rounded() / 2   // the wheel's half-dB steps
    }

    /// "96 dB/mW, 250 Ω, 3 V from the Mac": where the number comes from.
    var basis: String {
        let volts = jackVolts == 3 ? "3" : "1.25"
        return "\(Int(sensitivity)) dB/mW · \(Int(impedance)) Ω · \(volts) V from the Mac"
    }
}

/// The wired headphones the others are matched against.
/// Any headset can be it: wired ones with a known model get their offset from the spec sheet, others are
/// trusted at the offset they have.
struct CalibrationReference: Codable, Equatable {
    var uid: String
    var model: ReferenceHeadphones?
}

/// Soft noise into one ear of each of two outputs at once (the reference in one ear, the headset being
/// matched in the other), for turning one until both are equally loud. Pink noise, kept to the middle of
/// the range (about 200 Hz to 5 kHz) where ears compare best and earcups leak least.
final class MatchPlayer {
    /// Linear gains per output, left and right; written on the main thread, read by the audio thread.
    final class Gains: @unchecked Sendable {
        var left: Float = 0
        var right: Float = 0
    }

    private var engines: [AVAudioEngine] = []
    private(set) var gains: [Gains] = []
    private(set) var isPlaying = false

    /// The generator's own A-weighted level, per channel, in Decibel's dBFS.
    static let noiseLevel: Double = {
        var noise = Noise(sampleRate: 48_000)
        let samples = (0..<96_000).map { _ in noise.next() }
        return LevelMeter.aWeightedLevel(of: [samples], sampleRate: 48_000)
    }()

    /// Starts one engine per device; returns false if a device can't be opened.
    func start(devices: [AudioDeviceID]) -> Bool {
        stop()
        for id in devices {
            let gain = Gains()
            guard let engine = Self.engine(for: id, gain: gain) else { stop(); return false }
            engines.append(engine)
            gains.append(gain)
        }
        isPlaying = true
        return true
    }

    func stop() {
        engines.forEach { $0.stop() }
        engines = []
        gains = []
        isPlaying = false
    }

    private static func engine(for device: AudioDeviceID, gain: Gains) -> AVAudioEngine? {
        let engine = AVAudioEngine()
        guard let unit = engine.outputNode.audioUnit else { return nil }
        var id = device
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else { return nil }
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return nil }
        var noise = Noise(sampleRate: rate)
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let tick = Double(info.numer) / Double(info.denom) / 1e9
        var sampleClock = 0.0
        let source = AVAudioSourceNode(format: format) { _, timestamp, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let l = gain.left, r = gain.right
            // Pulses keyed to the host clock, so both outputs pulse together.
            let stamp = timestamp.pointee
            let start = stamp.mFlags.contains(.hostTimeValid) ? Double(stamp.mHostTime) * tick : sampleClock / rate
            sampleClock += Double(frameCount)
            for frame in 0..<Int(frameCount) {
                let x = noise.next() * Self.pulse(at: start + Double(frame) / rate)
                left[frame] = x * l
                right[frame] = x * r
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return nil }
        return engine
    }

    /// Half a second on, half off, with soft 25 ms edges: ears don't settle into a steady noise, so a
    /// difference stays as easy to hear after a minute as in the first seconds.
    static func pulse(at seconds: Double) -> Float {
        let t = seconds.truncatingRemainder(dividingBy: 1), ramp = 0.025
        guard t < 0.5 else { return 0 }
        let edge = min(t, 0.5 - t)
        return edge >= ramp ? 1 : Float(0.5 - 0.5 * cos(.pi * edge / ramp))
    }

    /// Pink noise (Paul Kellet's filter) through a gentle band-pass.
    struct Noise {
        private var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0, b6 = 0.0
        private var highPassIn = 0.0, highPassOut = 0.0, lowPass = 0.0
        private let highPassK: Double
        private let lowPassK: Double
        private var seed: UInt64 = 0x9E37_79B9_7F4A_7C15

        init(sampleRate: Double) {
            highPassK = exp(-2 * .pi * 200 / sampleRate)
            lowPassK = exp(-2 * .pi * 5000 / sampleRate)
        }

        mutating func next() -> Float {
            // xorshift: cheap, real-time safe white noise in −1…1.
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            let white = Double(Int64(bitPattern: seed)) / Double(Int64.max)
            b0 = 0.99886 * b0 + white * 0.0555179
            b1 = 0.99332 * b1 + white * 0.0750759
            b2 = 0.96900 * b2 + white * 0.1538520
            b3 = 0.86650 * b3 + white * 0.3104856
            b4 = 0.55000 * b4 + white * 0.5329522
            b5 = -0.7616 * b5 - white * 0.0168980
            let pink = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362) * 0.11
            b6 = white * 0.115926
            highPassOut = highPassK * (highPassOut + pink - highPassIn)
            highPassIn = pink
            lowPass = (1 - lowPassK) * highPassOut + lowPassK * lowPass
            return Float(lowPass)
        }
    }
}
