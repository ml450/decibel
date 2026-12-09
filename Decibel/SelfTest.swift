import Network
import AppKit
import AVFoundation
import Foundation

/// `Decibel.app/Contents/MacOS/Decibel --selftest` exercises the measurement → estimate → storage → dose
/// pipeline with synthetic audio and a throwaway database, then exits 0 (pass) or 1 (fail).
enum SelfTest {
    static func run() -> Bool {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            print("\(ok ? "PASS" : "FAIL")  \(name) — \(detail)")
            if !ok { failures += 1 }
        }
        func sine(_ f: Double, amplitude: Float, seconds: Double, sampleRate: Double) -> [Float] {
            (0..<Int(seconds * sampleRate)).map { amplitude * Float(sin(2 * .pi * f * Double($0) / sampleRate)) }
        }
        let sr = 48_000.0

        // 1. A-weighting response vs IEC 61672 nominal values, within Class 1 tolerance
        for (f, expected, tolerance) in [(31.5, -39.4, 1.5), (100.0, -19.1, 1.0), (1000.0, 0.0, 0.7),
                                          (4000.0, 1.0, 1.0), (10000.0, -2.5, 2.0)] {
            let s = sine(f, amplitude: 0.5, seconds: 2, sampleRate: sr)
            let gain = LevelMeter.aWeightedLevel(of: [s], sampleRate: sr) - LevelMeter.dbfs(of: [s])
            check("A-weighting \(Int(f)) Hz", abs(gain - expected) <= tolerance,
                  String(format: "%.2f dB (nominal %.1f ± %.1f)", gain, expected, tolerance))
        }

        // 2. Per-second meter, silence floor
        let meter = LevelMeter(sampleRate: sr)
        var levels: [Double?] = []
        meter.onSecond = { levels.append($0) }
        let loud = sine(1000, amplitude: 0.1, seconds: 3, sampleRate: sr)          // −23.0 dBFS
        let quiet = sine(1000, amplitude: 0.0004, seconds: 1, sampleRate: sr)      // −71 dBFS
        let silence = [Float](repeating: 0, count: Int(sr))
        for signal in [loud, silence, quiet] {
            var i = 0
            while i < signal.count {                       // feed in 1024-frame stereo buffers
                let n = min(1024, signal.count - i)
                let base = i
                meter.process(frameCount: n, channelCount: 2) { _, j in signal[base + j] }
                i += n
            }
        }
        // The output picker lists what Sound lists; the device playing now must be among them.
        let outputs = OutputDeviceMonitor.selectableOutputs()
        if let current = OutputDeviceMonitor.defaultOutputDevice() {
            check("output picker lists the current output", outputs.contains { $0.uid == current.uid },
                  outputs.map(\.name).joined(separator: ", "))
        }
        check("meter emits once per second", levels.count == 5, "\(levels.count) values")
        let first = levels.prefix(3).compactMap { $0 }
        check("meter level (1 kHz, −23.0 dBFS)", first.count == 3 && first.allSatisfy { abs($0 + 23.0) < 0.3 },
              first.map { String(format: "%.2f", $0) }.joined(separator: ", "))
        check("silence ignored (< −60 dBFS)", levels.count == 5 && levels[3] == nil && levels[4] == nil,
              "digital silence and −71 dBFS → nil")

        // 3. Estimate
        let profile = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: "test-airpods", name: "AirPods Pro", transport: .bluetooth))
        check("AirPods default profile", profile.kind == .headphones && profile.offset == 100, "\(profile.kind.label), \(profile.offset) dB")
        let mac = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: "mac", name: "MacBook Pro Speakers", transport: .builtIn))
        check("Mac speakers default profile", mac.kind == .macSpeakers && mac.offset == 95, "\(mac.kind.label), \(mac.offset) dB")
        check("Bluetooth address from a UID", AppModel.bluetoothAddress("80-99-E7-1C-41-62:output") == "80:99:E7:1C:41:62"
                && AppModel.bluetoothAddress("BuiltInSpeakerDevice") == nil
                && AppModel.bluetoothAddress("1C:AF:4A:C3:BC:2C-44042667332958-screen") == nil, "dashes to colons")
        let xm5 = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: "xm5", name: "WH-1000XM5", transport: .bluetooth))
        check("XM5 default profile", xm5.kind == .headphones && xm5.offset == 105, "\(xm5.kind.label), \(xm5.offset) dB")
        // The headphone jack: told apart from the Mac's speakers, and its profiles keep the jack's uid.
        let jack = OutputDevice(id: 0, uid: "BuiltInHeadphoneOutputDevice", name: "External Headphones", transport: .builtIn)
        let speakers = OutputDevice(id: 0, uid: "BuiltInSpeakerDevice", name: "Mac Studio Speakers", transport: .builtIn)
        check("headphone jack recognised", AppModel.isJack(jack) && !AppModel.isJack(speakers)
              && AppModel.jackBase("BuiltInHeadphoneOutputDevice#3f2a1b0c") == jack.uid
              && AppModel.jackBase(jack.uid) == jack.uid, "jack vs speakers, profile uids")
        // Every picture the device list can show must exist, or the row draws a blank circle.
        let symbols = ["macstudio.fill", "macmini.fill", "macpro.gen3.fill", "desktopcomputer", "display",
                       "laptopcomputer", "headphones", "hifispeaker.fill", "airpods", "airpodspro", "airpodsmax"]
        let missing = (symbols + DeviceProfile.iconChoices).filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
        check("device symbols exist", missing.isEmpty, missing.isEmpty ? "\(Set(symbols + DeviceProfile.iconChoices).count) symbols" : missing.joined(separator: ", "))
        let omni = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: "omni", name: "Arctis Nova Pro Omni", transport: .usb))
        check("Arctis default profile", omni.kind == .headphones, omni.kind.label)

        // 3b. Volume curves and the GameHub
        check("believable dB curve", OutputDeviceMonitor.Curve.isSane(full: 0, half: -31.8, range: (-63.5, 0)),
              "MacBook speakers: 1 → 0, 0.5 → −31.8 dB")
        check("bogus dB curve rejected", !OutputDeviceMonitor.Curve.isSane(full: 1, half: 0.5, range: (-64, 0)),
              "BlackHole: 1 → +1, 0.5 → +0.5 dB")
        check("typical curve", abs(OutputDeviceMonitor.typicalDecibels(0.5, span: 63.5) + 31.75) < 0.01
                && OutputDeviceMonitor.typicalDecibels(1, span: nil) == 0,
              String(format: "0.5 → %.2f dB", OutputDeviceMonitor.typicalDecibels(0.5, span: 63.5)))
        check("GameHub wheel report", GameHub.parse([0x07, 0x25, 0x14, 0, 0]) == .wheel(attenuation: 20), "07 25 14 → −20 dB")
        check("GameHub status reply", GameHub.parse([0x01, 0xB0, 0, 0, 4, 1, 0x5B]) == .status, "01 b0 … → answering")
        check("GameHub other report", GameHub.parse([0x07, 0x40, 0x01]) == .other, "07 40 01 → ignored")

        // The open shortcut: Control twice by default; held, slow or with a key between doesn't count.
        let ctl = UInt16(59), aKey = UInt16(0), opt = UInt16(58)
        enum K { case mod(UInt16, Bool), key(UInt16, Bool), click }
        func plays(_ combo: KeyCombo, _ events: [(K, Double)]) -> Int {
            var d = ComboDetector(combo: combo)
            return events.filter { e, t in
                switch e {
                case .mod(let c, let down): d.feed(code: c, isModifier: true, flagSet: down, keyDown: false, at: t)
                case .key(let c, let down): d.feed(code: c, isModifier: false, flagSet: false, keyDown: down, at: t)
                case .click: { d.interrupt(); return false }()
                }
            }.count
        }
        let c = K.mod(ctl, true), r = K.mod(ctl, false)
        check("Control twice", plays(.controlTwice, [(c, 0), (r, 0.1), (c, 0.2), (r, 0.3)]) == 1
              && plays(.controlTwice, [(c, 0), (r, 0.5), (c, 0.6), (r, 0.7)]) == 0
              && plays(.controlTwice, [(c, 0), (r, 0.1), (c, 0.8), (r, 0.9)]) == 0
              && plays(.controlTwice, [(c, 0), (r, 0.1), (.key(aKey, true), 0.15), (.key(aKey, false), 0.17), (c, 0.2), (r, 0.3)]) == 0
              && plays(.controlTwice, [(c, 0), (.click, 0.05), (r, 0.1), (c, 0.2), (r, 0.3)]) == 0
              && plays(.controlTwice, [(c, 0), (.mod(opt, true), 0.05), (.mod(opt, false), 0.08), (r, 0.1), (c, 0.2), (r, 0.3)]) == 0,
              "two quick taps open; held, slow or with a key between don't")
        let optA = KeyCombo(keys: [.init(code: opt), .init(code: aKey, label: "A")])
        check("two-key shortcut", plays(optA, [(.mod(opt, true), 0), (.key(aKey, true), 2)]) == 1
              && plays(optA, [(.key(aKey, true), 0)]) == 0
              && plays(KeyCombo(keys: [.init(code: ctl)], taps: 3), [(c, 0), (r, 0.1), (c, 0.2), (r, 0.3), (c, 0.4), (r, 0.5)]) == 1
              && optA.display == "⌥A" && KeyCombo.controlTwice.display == "⌃⌃",
              "⌥ held while finding A opens at once; three taps when set to three")
        var down = [0]
        while down.last! < 56 { down.append(GameHub.step(from: down.last!, louder: false)) }
        check("GameHub key steps", down.count == 17 && GameHub.step(from: 11, louder: true) == 7
                && GameHub.step(from: 12, louder: true) == 11 && GameHub.step(from: 0, louder: true) == 0,
              "16 presses from 0 to 56 dB, 3.5 dB apart")
        check("GameHub audio recognised", GameHub.isGameHubAudio(name: "Arctis Nova Pro Omni", transport: .usb)
                && !GameHub.isGameHubAudio(name: "Arctis Nova Pro Omni (Matias)", transport: .bluetooth), "USB only")
        let up = VolumeKeys.decode(subtype: 8, data1: 0x0000_0A00)
        let downUp = VolumeKeys.decode(subtype: 8, data1: 0x0001_0B00)
        let mute = VolumeKeys.decode(subtype: 8, data1: 0x0007_0A01)
        check("volume key decoding", up == .init(key: .up, down: true) && downUp == .init(key: .down, down: false)
                && mute == .init(key: .mute, down: true) && VolumeKeys.decode(subtype: 8, data1: 0x0010_0A00) == nil
                && VolumeKeys.decode(subtype: 7, data1: 0) == nil, "up, down (released), mute (repeat), play ignored")

        let spl = -23.0 + (-10.0) + profile.offset
        check("SPL = dBFS + volume dB + offset", abs(spl - 67) < 0.001, "−23 + −10 + 100 = \(spl)")

        // 4. Dose maths
        check("dose 80 dB × 40 h = 100%", abs(Dose.fraction(seconds: 40 * 3600, db: 80) - 1) < 1e-9, "")
        check("dose 83 dB × 20 h = 100%", abs(Dose.fraction(seconds: 20 * 3600, db: 83) - 1) < 1e-9, "")
        check("dose 90 dB × 4 h ≈ 100%", abs(Dose.fraction(seconds: 4 * 3600, db: 90) - 1) < 0.01,
              String(format: "%.3f", Dose.fraction(seconds: 4 * 3600, db: 90)))

        // 5. Storage round-trip
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DecibelSelfTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let store = try DecibelStore(directory: dir)
            try store.save(profile)
            try store.save(mac)
            check("profiles persisted", try store.devices().count == 2, "")

            // Loudness history: saved, a resumed one updated in place, then deleted.
            var entry = LoudnessEntry(started: Date(), title: "Test – Song", source: nil, integrated: -14.2,
                                      truePeak: nil, range: 5, seconds: 30, target: -14)
            entry.id = try store.save(entry)
            entry.integrated = -13.8
            try store.save(entry)
            try store.setLoudnessHidden(id: entry.id!, true)
            try store.renameLoudness(id: entry.id!, title: "Renamed")
            try store.save(entry)   // saving again keeps it hidden
            let saved = try store.loudnessHistory()
            let ok = saved.count == 1 && saved[0].integrated == -13.8 && saved[0].source == nil && saved[0].truePeak == nil
                && saved[0].hidden
            try store.deleteLoudness(id: entry.id!)
            let emptied = try store.loudnessHistory().isEmpty
            check("loudness history", ok && emptied, "saved, hidden, renamed, updated, deleted")

            // The timeline: half-second slots that merge as it grows, and survive a save.
            var curve = LoudnessCurve()
            for h in 0..<(LoudnessCurve.maxPoints * 5 + 7) { curve.add(momentary: h == 4321 ? -3 : -20, hop: 0.1) }
            var withCurve = LoudnessEntry(started: Date(), title: "Curve", source: nil, integrated: -20,
                                          truePeak: nil, range: nil, seconds: 0, target: -14, curve: curve)
            withCurve.id = try store.save(withCurve)
            let reread = try store.loudnessHistory().first { $0.id == withCurve.id }?.curve
            let loudest = curve.loudest
            check("loudness timeline", reread == curve && curve.values.count <= LoudnessCurve.maxPoints
                    && curve.interval == 1 && loudest?.lufs == -3 && abs((loudest?.time ?? 0) - 432) < 1,
                  "\(curve.values.count) slots of \(curve.interval) s, loudest at \(loudest?.time ?? -1) s")
            try store.deleteLoudness(id: withCurve.id!)

            // Settings kept with the history: cleared from UserDefaults (as Uninstall does), they come back.
            let suite = "DecibelSelfTest-\(UUID().uuidString)"
            if let defaults = UserDefaults(suiteName: suite) {
                defaults.set(["dev": 250.0], forKey: "deviceImpedances")
                defaults.set(["dev", "dev#2"], forKey: "jackOutputs")
                store.saveSettings(from: defaults)
                defaults.removePersistentDomain(forName: suite)
                store.restoreSettings(into: defaults)
                let ok = (defaults.dictionary(forKey: "deviceImpedances") as? [String: Double]) == ["dev": 250]
                    && defaults.stringArray(forKey: "jackOutputs") == ["dev", "dev#2"]
                check("device settings survive Uninstall with history", ok, "")
                defaults.removePersistentDomain(forName: suite)
            }

            let now = Date()
            let m0 = Int64(now.timeIntervalSince1970) / 60 * 60 - 600
            var batch1: [DecibelStore.MinuteKey: LevelAccumulator] = [:]
            for _ in 0..<60 { batch1[.init(minute: m0, uid: profile.uid), default: .init()].add(db: 70) }
            for _ in 0..<20 { batch1[.init(minute: m0 + 60, uid: profile.uid), default: .init()].add(db: 70) }
            for _ in 0..<60 { batch1[.init(minute: m0, uid: mac.uid), default: .init()].add(db: 90) }
            try store.add(batch1)
            // A second flush into the same (partial) minute must accumulate, not overwrite.
            var batch2: [DecibelStore.MinuteKey: LevelAccumulator] = [:]
            for _ in 0..<10 { batch2[.init(minute: m0 + 60, uid: profile.uid), default: .init()].add(db: 70) }
            try store.add(batch2)

            let s = try store.summary(for: .week, now: now)
            check("total seconds", s.seconds == 150, "\(s.seconds) s")
            let a = s.devices[profile.uid], b = s.devices[mac.uid]
            check("per-device time & level", a?.seconds == 90 && abs((a?.avgDB ?? 0) - 70) < 0.01
                  && b?.seconds == 60 && abs((b?.avgDB ?? 0) - 90) < 0.01,
                  String(format: "AirPods %.0f s @ %.1f dB, Mac %.0f s @ %.1f dB", a?.seconds ?? 0, a?.avgDB ?? 0, b?.seconds ?? 0, b?.avgDB ?? 0))
            let expectedLeq = 10 * log10((90 * 1e7 + 60 * 1e9) / 150)
            check("range average is energy-based (Leq)", abs((s.avgDB ?? 0) - expectedLeq) < 0.01,
                  String(format: "%.2f dB (expected %.2f)", s.avgDB ?? 0, expectedLeq))
            check("daily buckets", !s.buckets.isEmpty && s.buckets.reduce(0) { $0 + $1.seconds } == 150, "\(s.buckets.count) bucket(s)")
            let dose = try store.weeklyDose(now: now)
            let expectedDose = Dose.fraction(seconds: 90, db: 70) + Dose.fraction(seconds: 60, db: 90)
            check("rolling 7-day dose", abs(dose - expectedDose) < 1e-9, String(format: "%.4f%%", dose * 100))

            var renamed = profile
            renamed.customName = "My AirPods"
            renamed.hidden = true
            try store.save(renamed)
            let back = try store.devices().first { $0.uid == profile.uid }
            check("custom name and hidden kept", back?.displayName == "My AirPods" && back?.hidden == true
                  && back?.name == profile.name, back?.displayName ?? "missing")
            try store.deleteDevice(mac.uid)
            let after = try store.summary(for: .week, now: now)
            check("removing a device forgets its history", try store.devices().count == 1
                  && after.devices[mac.uid] == nil && after.seconds == 90, "\(after.seconds) s left")
            let minute = DateInterval(start: Date(timeIntervalSince1970: TimeInterval(m0 + 60)), duration: 60)
            try store.deleteMinutes(in: minute, device: "someone-else")
            let untouched = try store.summary(for: .week, now: now).seconds
            try store.deleteMinutes(in: minute, device: profile.uid)
            let reset = try store.summary(for: .week, now: now).seconds
            check("resetting a bar forgets only that time", untouched == 90 && reset == 60, "\(untouched) → \(reset) s")
        } catch {
            check("storage", false, error.localizedDescription)
        }

        // 6. Syncing between two Macs, through a shared folder (iCloud Drive in real use).
        MainActor.assumeIsolated {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("DecibelSyncTest-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let suites = ["DecibelSyncA-\(UUID().uuidString)", "DecibelSyncB-\(UUID().uuidString)"]
            guard let da = UserDefaults(suiteName: suites[0]), let db = UserDefaults(suiteName: suites[1]) else { return }
            defer { suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) } }
            do {
                let a = try DecibelStore(directory: root.appendingPathComponent("a"))
                let b = try DecibelStore(directory: root.appendingPathComponent("b"))
                let shared = root.appendingPathComponent("iCloud")
                da.set(1000.0, forKey: "syncSince")
                db.set(2000.0, forKey: "syncSince")   // B joined later
                da.set("pink", forKey: "accent")
                db.set("blue", forKey: "accent")
                let now = Int64(Date().timeIntervalSince1970) / 60 * 60 - 600
                var minutesA: [DecibelStore.MinuteKey: LevelAccumulator] = [:]
                for _ in 0..<60 { minutesA[.init(minute: now, uid: "headphones"), default: .init()].add(db: 80) }
                try a.add(minutesA)
                var minutesB: [DecibelStore.MinuteKey: LevelAccumulator] = [:]
                for _ in 0..<30 { minutesB[.init(minute: now + 60, uid: "headphones"), default: .init()].add(db: 80) }
                try b.add(minutesB)
                // Calibrated on A; B only made its automatic profile.
                var phones = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: "headphones", name: "Phones", transport: .bluetooth))
                try b.save(phones, byUser: false)
                phones.offset = 91.5
                phones.calibrated = true
                try a.save(phones)
                let entry = LoudnessEntry(started: Date(), title: "Mix", source: nil, integrated: -14, truePeak: -1,
                                          range: 6, seconds: 60, target: -14)
                let entryID = try a.save(entry)

                let ea = SyncEngine(store: a, defaults: da, folder: shared, name: "A")
                let eb = SyncEngine(store: b, defaults: db, folder: shared, name: "B")
                ea.sync(); eb.sync(); ea.sync()
                let both = try a.summary(for: .week).seconds == 90 && b.summary(for: .week).seconds == 90
                check("sync: listening on both Macs counts on each", both, "")
                let p = try b.devices().first { $0.uid == "headphones" }
                check("sync: a calibration wins over an automatic profile", p?.offset == 91.5 && p?.calibrated == true,
                      "\(p?.offset ?? 0)")
                check("sync: settings of the Mac that synced first", db.string(forKey: "accent") == "pink"
                      && da.string(forKey: "accent") == "pink", db.string(forKey: "accent") ?? "none")
                check("sync: loudness measurements", try b.loudnessHistory().count == 1, "")

                // Changed on B later: A follows. Deleted on A: gone on B.
                db.set("green", forKey: "accent")
                try a.deleteLoudness(id: entryID)
                eb.sync(); ea.sync(); eb.sync()
                check("sync: the latest change wins", da.string(forKey: "accent") == "green", da.string(forKey: "accent") ?? "none")
                check("sync: deletions", try b.loudnessHistory().isEmpty && a.loudnessHistory().isEmpty, "")
                // Nothing changed: nothing written again, no back-and-forth.
                let before = try FileManager.default.contentsOfDirectory(atPath: shared.path).flatMap { mac in
                    try FileManager.default.contentsOfDirectory(at: shared.appendingPathComponent(mac),
                                                                includingPropertiesForKeys: [.contentModificationDateKey])
                        .map { ($0.path, try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) }
                }
                ea.sync(); eb.sync(); ea.sync()
                let after = try FileManager.default.contentsOfDirectory(atPath: shared.path).flatMap { mac in
                    try FileManager.default.contentsOfDirectory(at: shared.appendingPathComponent(mac),
                                                                includingPropertiesForKeys: [.contentModificationDateKey])
                        .map { ($0.path, try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) }
                }
                check("sync: settles", before.map(\.0) == after.map(\.0) && before.map(\.1) == after.map(\.1), "")

                // The other Macs are named.
                var peers: [SyncPeer] = []
                ea.onPeers = { peers = $0 }
                ea.sync()
                check("sync: sees the other Mac", peers.map(\.name) == ["B"], peers.map(\.name).joined(separator: ", "))
                // Starting from B's settings, though A's changed later.
                da.set("red", forKey: "accent")
                ea.sync()
                ea.adopt(from: SyncEngine.machineID(db))
                check("sync: start from the other Mac", da.string(forKey: "accent") == "green", da.string(forKey: "accent") ?? "none")
                // B recalibrates, then A's calibration is put on every Mac.
                var changedOnB = try b.devices().first { $0.uid == "headphones" }!
                changedOnB.offset = 80
                try b.save(changedOnB)
                eb.sync()
                ea.useThisMac()
                eb.sync()
                let kept = try b.devices().first { $0.uid == "headphones" }?.offset
                check("sync: start from this Mac", kept == 91.5, "\(kept ?? 0)")
                // Earlier listening from one Mac only (A: 60 s at `now`, B: 30 s a minute later).
                let me = SyncEngine.machineID(da), them = SyncEngine.machineID(db)
                try a.setEarlierListening(keep: me, before: Double(now + 120), me: me)
                let onlyA = try a.summary(for: .week).seconds
                try a.setEarlierListening(keep: them, before: Double(now + 120), me: me)
                let onlyB = try a.summary(for: .week).seconds
                try a.setEarlierListening(keep: nil, before: 0, me: me)
                let all = try a.summary(for: .week).seconds
                check("sync: earlier listening from one Mac or both", onlyA == 60 && onlyB == 30 && all == 90,
                      "\(onlyA), \(onlyB), \(all)")

                // Just turned on, nothing picked yet: finds B, takes nothing.
                let c = try DecibelStore(directory: root.appendingPathComponent("c"))
                let dc = UserDefaults(suiteName: suites[0] + "c")!
                defer { UserDefaults.standard.removePersistentDomain(forName: suites[0] + "c") }
                dc.set("orange", forKey: "accent")
                let ec = SyncEngine(store: c, defaults: dc, folder: shared, name: "C")
                ec.waiting = true
                var seenByC: [SyncPeer] = []
                ec.onPeers = { seenByC = $0 }
                ec.sync()
                let cHeard = try c.summary(for: .week).seconds
                check("sync: waiting finds the others, takes nothing",
                      seenByC.count == 2 && dc.string(forKey: "accent") == "orange" && cHeard == 0,
                      "\(seenByC.count) Macs, \(dc.string(forKey: "accent") ?? "none")")
                // A says what it started from: waiting C hears it, to follow instead of asking.
                ea.startedFrom = SyncStart(settingsFrom: ea.machine, earlier: "")
                ea.sync()
                var heard: [String: SyncStart] = [:]
                ec.onPeerStarted = { mac, start in if let start { heard[mac] = start } }
                ec.sync()
                check("sync: a waiting Mac hears what another started from",
                      heard[ea.machine]?.settingsFrom == ea.machine, "\(heard.count)")
                ec.onPeerStarted = nil
                ea.startedFrom = nil
                // A starts over (waiting again): its old state goes, so a waiting Mac no longer takes it as started.
                ea.waiting = true
                ea.sync()
                heard = [:]
                ec.onPeerStarted = { mac, start in heard[mac] = start ?? SyncStart(settingsFrom: "", earlier: "") }
                ec.sync()
                check("sync: starting over, a Mac's old state doesn't count as started", heard[ea.machine] == nil, "\(heard.keys.count)")
                ec.onPeerStarted = nil
                ea.waiting = false
                ea.sync()
                // Two Macs both just turned on (nothing picked on either): they still find each other.
                let lonely = root.appendingPathComponent("waiting")
                let dw = UserDefaults(suiteName: suites[0] + "w")!
                defer { UserDefaults.standard.removePersistentDomain(forName: suites[0] + "w") }
                let ew = SyncEngine(store: try DecibelStore(directory: root.appendingPathComponent("w")), defaults: dw, folder: lonely, name: "W")
                let ec2 = SyncEngine(store: c, defaults: dc, folder: lonely, name: "C")
                ew.waiting = true; ec2.waiting = true
                var seenByW: [SyncPeer] = []
                ew.onPeers = { seenByW = $0 }
                ec2.sync(); ew.sync()
                check("sync: two waiting Macs find each other", seenByW.map(\.name) == ["C"], "\(seenByW.map(\.name))")
                // B turns syncing off (its folder goes): A drops B's listening.
                try FileManager.default.removeItem(at: shared.appendingPathComponent(SyncEngine.machineID(db)))
                ea.sync()
                check("sync: a Mac turned off leaves", try a.summary(for: .week).seconds == 60, "")

                // Pairing with a code over the network (here, this Mac to itself), then files go across.
                let la = LocalLink(machine: "mac-a", name: "A", outbox: root.appendingPathComponent("outA"),
                                   inbox: root.appendingPathComponent("inA"), defaults: da, advertise: false, relay: nil, frozenFolder: root.appendingPathComponent("frozen"))
                let lb = LocalLink(machine: "mac-b", name: "B", outbox: root.appendingPathComponent("outB"),
                                   inbox: root.appendingPathComponent("inB"), defaults: db, advertise: false, relay: nil, frozenFolder: root.appendingPathComponent("frozen"))
                la.start(); lb.start()
                func wait(_ until: () -> Bool) {
                    let deadline = Date().addingTimeInterval(5)
                    while !until() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                }
                wait { la.port != nil && lb.port != nil }
                if let portA = la.port.flatMap(NWEndpoint.Port.init(rawValue:)),
                   let portB = lb.port.flatMap(NWEndpoint.Port.init(rawValue:)) {
                    let atA = NWEndpoint.hostPort(host: "127.0.0.1", port: portA)
                    let atB = NWEndpoint.hostPort(host: "127.0.0.1", port: portB)
                    let shown = la.showCode()
                    var wrong: Result<LinkedMac, LocalLink.PairError>?
                    lb.pair(code: shown == "000000" ? "111111" : "000000", candidates: [atA]) { wrong = $0 }
                    wait { wrong != nil }
                    var right: Result<LinkedMac, LocalLink.PairError>?
                    lb.pair(code: shown, candidates: [atA]) { right = $0 }
                    wait { right != nil && la.linked.count == 1 }
                    let keysMatch = la.linked.first?.key == lb.linked.first?.key && la.linked.first?.key != nil
                    var wrongRefused = false
                    if case .failure(.wrongCode) = wrong { wrongRefused = true }
                    check("pairing with a code", wrongRefused && keysMatch && lb.linked.first?.name == "A",
                          "wrong code refused: \(wrongRefused), same key: \(keysMatch)")
                    try FileManager.default.createDirectory(at: root.appendingPathComponent("outA"), withIntermediateDirectories: true)
                    try Data("{\"hello\":1}".utf8).write(to: root.appendingPathComponent("outA/state.json"))
                    la.push(overriding: ["mac-b": atB])
                    let arrived = root.appendingPathComponent("inB/mac-a/state.json")
                    wait { FileManager.default.fileExists(atPath: arrived.path) }
                    check("paired Macs send their files, encrypted",
                          (try? Data(contentsOf: arrived)) == Data("{\"hello\":1}".utf8), "")
                } else {
                    check("pairing with a code", false, "no listener")
                }
                la.stop(); lb.stop()

                // The same between Macs on different networks, through the relay (here, one in memory).
                let dr = UserDefaults(suiteName: suites[0] + "r")!, ds = UserDefaults(suiteName: suites[0] + "s")!
                defer { [suites[0] + "r", suites[0] + "s"].forEach { UserDefaults.standard.removePersistentDomain(forName: $0) } }
                // DECIBEL_RELAY=<url>: through a real one instead (relay/: npm run dev).
                let relay: RelayBoxes = ProcessInfo.processInfo.environment["DECIBEL_RELAY"]
                    .flatMap(URL.init(string:)).map { HTTPRelay(base: $0) } ?? MemoryRelay()
                let lr = LocalLink(machine: "mac-r", name: "R", outbox: root.appendingPathComponent("outR"),
                                   inbox: root.appendingPathComponent("inR"), defaults: dr, advertise: false, relay: relay, frozenFolder: root.appendingPathComponent("frozenf"))
                let ls = LocalLink(machine: "mac-s", name: "S", outbox: root.appendingPathComponent("outS"),
                                   inbox: root.appendingPathComponent("inS"), defaults: ds, advertise: false, relay: relay, frozenFolder: root.appendingPathComponent("frozenf"))
                func waitLong(_ until: () -> Bool) {
                    let deadline = Date().addingTimeInterval(12)
                    while !until() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
                }
                let farCode = lr.showCode()
                var farWrong: Result<LinkedMac, LocalLink.PairError>?
                ls.pair(code: farCode == "000000" ? "111111" : "000000", candidates: []) { farWrong = $0 }
                waitLong { farWrong != nil }
                var farRight: Result<LinkedMac, LocalLink.PairError>?
                ls.pair(code: farCode, candidates: []) { farRight = $0 }
                waitLong { farRight != nil && lr.linked.count == 1 }
                var farNotFound = false, farPaired = false
                if case .failure(.notFound) = farWrong { farNotFound = true }
                if case .success = farRight { farPaired = true }
                let farKeys = lr.linked.first?.key != nil && lr.linked.first?.key == ls.linked.first?.key
                check("pairing with a code, apart", farNotFound && farPaired && farKeys && ls.linked.first?.name == "R",
                      "wrong: \(String(describing: farWrong)), right: \(String(describing: farRight)), same key: \(farKeys)")
                try FileManager.default.createDirectory(at: root.appendingPathComponent("outR"), withIntermediateDirectories: true)
                let big = Data(("{\"minutes\":[" + Array(repeating: "60", count: 50_000).joined(separator: ",") + "]}").utf8)
                try big.write(to: root.appendingPathComponent("outR/minutes-2026-12.json"))
                lr.push()
                let farFile = root.appendingPathComponent("inS/mac-r/minutes-2026-12.json")
                waitLong {
                    if !FileManager.default.fileExists(atPath: farFile.path) { ls.pull() }
                    return FileManager.default.fileExists(atPath: farFile.path)
                }
                check("paired Macs apart send their files, encrypted", (try? Data(contentsOf: farFile)) == big, "")
                // R switches S off: S follows, both keep it listed; R switches it on again: S follows again.
                lr.setConnected("mac-s", false)
                waitLong {
                    ls.pull()
                    return ls.linked.first?.isPaused == true
                }
                let bothOff = lr.linked.first?.isPaused == true && ls.linked.first?.isPaused == true
                lr.setConnected("mac-s", true)
                waitLong {
                    ls.pull()
                    return ls.linked.first?.isPaused == false
                }
                check("disconnecting for now: both switch off, then on again, still listed",
                      bothOff && lr.linked.count == 1 && ls.linked.first?.isPaused == false,
                      "off: \(bothOff), S paused: \(String(describing: ls.linked.first?.paused))")
                                // R disconnects: S hears it and stops too; what S got from R stays (frozen), nothing is sent anymore.
                lr.disconnect("mac-s")
                waitLong {
                    ls.pull()
                    return ls.linked.isEmpty
                }
                let frozenFile = root.appendingPathComponent("frozenf/mac-r/minutes-2026-12.json")
                check("disconnecting: both stop, each keeps what it has",
                      lr.linked.isEmpty && ls.linked.isEmpty && (try? Data(contentsOf: frozenFile)) == big,
                      "R linked \(lr.linked.count), S linked \(ls.linked.count)")
                lr.stop(); ls.stop()
            } catch {
                check("sync", false, error.localizedDescription)
            }
        }

        // A default offset set for one device is that device's only.
        let defaults = OffsetDefaults.shared, kept = defaults.persists
        defaults.persists = false
        var one = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: "selftest-a", name: "Test", transport: .bluetooth))
        let other = DeviceProfile.automatic(for: OutputDevice(id: 0, uid: "selftest-b", name: "Test", transport: .bluetooth))
        defaults.set(93, for: one.uid)
        let picked = one.defaultOffset, others = other.defaultOffset
        defaults.set(nil, for: one.uid)
        one.offset = one.defaultOffset
        check("own default offset per device", picked == 93 && others == other.kind.defaultOffset
              && one.offset == one.kind.defaultOffset, "\(picked), other \(others)")
        defaults.persists = kept

        // 7. Loudness (EBU Tech 3341 reference cases)
        func loudness(_ parts: [(dbfs: Double, seconds: Double)], frequency: Double = 1000, phase: Double = 0) -> LoudnessMeter {
            let meter = LoudnessMeter(sampleRate: sr)
            for part in parts {
                let amp = pow(10, part.dbfs / 20)
                let n = Int(part.seconds * sr)
                var i = 0
                while i < n {
                    let count = min(4800, n - i)
                    let base = i
                    meter.process(frameCount: count, channelCount: 2) { _, j in
                        Float(amp * sin(2 * .pi * frequency * Double(base + j) / sr + phase))
                    }
                    i += count
                }
            }
            return meter
        }
        let ebu1 = loudness([(-23, 20)])
        check("LUFS: stereo 1 kHz at −23 dBFS = −23 LUFS", abs((ebu1.integratedNow ?? 0) + 23) < 0.1,
              String(format: "%.2f LUFS", ebu1.integratedNow ?? .nan))
        let ebu3 = loudness([(-36, 10), (-23, 60), (-36, 10)])
        check("LUFS: gating (−36/−23/−36) = −23 LUFS", abs((ebu3.integratedNow ?? 0) + 23) < 0.1,
              String(format: "%.2f LUFS", ebu3.integratedNow ?? .nan))
        let silent = loudness([(-80, 5)])
        check("LUFS: below −70 is gated out", silent.integratedNow == nil, "nil")
        let lra = loudness([(-20, 20), (-30, 20)])
        check("loudness range (−20/−30) ≈ 10 LU", abs((lra.rangeNow ?? 0) - 10) < 1,
              String(format: "%.1f LU", lra.rangeNow ?? .nan))
        // fs/4 sine at 45°: samples only reach −3 dB of the true peak.
        let tp = loudness([(-6.02, 2)], frequency: sr / 4, phase: .pi / 4)
        check("true peak finds inter-sample peaks", abs((tp.truePeakNow ?? 0) + 6.02) < 0.3,
              String(format: "%.2f dBTP (sample peak −9.03)", tp.truePeakNow ?? .nan))

        // A dropped file: 20 s of stereo 1 kHz at −23 dBFS written to a WAV and measured whole = −23 LUFS.
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("DecibelSelfTest-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
            let amp = Float(pow(10, -23.0 / 20))
            let chunk: AVAudioFrameCount = 4800
            // Its own scope: the WAV's header is finished when the file closes.
            try {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            for block in 0..<Int(20 * sr) / Int(chunk) {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk)!
                buffer.frameLength = chunk
                for i in 0..<Int(chunk) {
                    let v = amp * Float(sin(2 * .pi * 1000 * Double(block * Int(chunk) + i) / sr))
                    buffer.floatChannelData![0][i] = v
                    buffer.floatChannelData![1][i] = v
                }
                try file.write(from: buffer)
            }
            }()
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var result: LoudnessReading?
            Task.detached {
                result = try? await FileLoudness.measure(url) { _ in }
                done.signal()
            }
            done.wait()
            check("LUFS of a dropped file (WAV, −23 dBFS) = −23 LUFS",
                  abs((result?.integrated ?? 0) + 23) < 0.1 && abs((result?.seconds ?? 0) - 20) < 0.2,
                  String(format: "%.2f LUFS, %.1f s", result?.integrated ?? .nan, result?.seconds ?? .nan))
        } catch {
            check("LUFS of a dropped file", false, error.localizedDescription)
        }

        // 8. Update version comparison
        do {
            let all: (String) -> Bool = { _ in true }
            let normal = URL(fileURLWithPath: "/Applications/Decibel.app")
            let downloads = URL(fileURLWithPath: "/Users/x/Downloads/Decibel.app")
            let translocated = URL(fileURLWithPath: "/private/var/folders/ab/T/AppTranslocation/1234/d/Decibel.app")
            let dmg = URL(fileURLWithPath: "/Volumes/Decibel/Decibel.app")
            let ok = Updater.installTarget(running: normal, writable: all) == normal
                && Updater.installTarget(running: downloads, writable: all) == downloads
                && Updater.installTarget(running: translocated, writable: all).path == "/Applications/Decibel.app"
                && Updater.installTarget(running: dmg, writable: all).path == "/Applications/Decibel.app"
                && Updater.installTarget(running: downloads, writable: { $0 == "/Applications" }).path == "/Applications/Decibel.app"
            check("update target", ok, "in place when writable; translocated, disk image or read-only go to /Applications")
        }
        do {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Europe/Oslo")!
            let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 15))!   // a Wednesday
            let week = TimeRange.week.interval(now: now, offset: -1, calendar: cal)
            let day = TimeRange.day.interval(now: now, offset: -2, calendar: cal)
            let ok = cal.component(.day, from: week.start) == 2 && cal.component(.day, from: week.end) == 9
                && cal.component(.day, from: day.start) == 9 && day.duration == 86_400
            check("period scrolling", ok, "week −1 = Nov 2–8, day −2 = Nov 9")
        }
        // GameHub EQ: the feature report matches the layout confirmed on a real Omni, and the gate
        // refuses anything else (the same channel carries firmware).
        var gains = [Double](repeating: 0, count: 10)
        gains[5] = 2   // 1 kHz, +2 dB
        let eq = GameHub.eqReport(gains) ?? []
        let band6 = eq.count == 1036 ? Array(eq[(3 + 6 + 61 + 5 * 6)..<(3 + 6 + 61 + 6 * 6)]) : []
        check("GameHub EQ report", eq.count == 1036 && Array(eq.prefix(3)) == [0x01, 0x1B, 0x04]
              && band6 == [0xE8, 0x03, 0x01, 0x14, 0x86, 0x05], band6.map { String(format: "%02X", $0) }.joined(separator: " "))
        var bad = eq
        if !bad.isEmpty { bad[1] = 0x02 }
        check("GameHub EQ gate", GameHub.eqReport([Double](repeating: 11, count: 10)) == nil
              && GameHub.eqReport([0, 0]) == nil && !GameHub.isSafeEQReport(bad)
              && !GameHub.isSafeEQReport(Array(eq.prefix(1035))), "refuses other opcodes, lengths and gains")

        let six = GameHub.bands([0, 0, 0, 6, 0, 0])
        check("GameHub EQ six points to ten bands", six.count == 10 && six[5] == 6 && six[0] == 0 && six[9] == 0
              && GameHub.bands([3, 3, 3, 3, 3, 3]).allSatisfy { $0 == 3 }
              && GameHub.eqPresets.allSatisfy { $0.gains.count == 6 }, six.map { String($0) }.joined(separator: " "))

        check("beta versions", Updater.isNewer("3.2-beta", than: "3.1") && Updater.isNewer("3.2", than: "3.2-beta")
              && !Updater.isNewer("3.1", than: "3.2-beta") && Updater.displayVersion("3.2-beta") == "3.2 beta",
              "3.1 < 3.2 beta < 3.2")
        let sonyFrame = SonyHeadset.frame(type: 0x0C, seq: 0, payload: SonyHeadset.setCurve([0, 0, 2, 0, 0, 0]))
        let sonyHex = sonyFrame.map { String(format: "%02X", $0) }.joined(separator: " ")
        check("Sony EQ frame", sonyHex == "3E 0C 00 00 00 00 0A 58 00 A0 06 0A 0A 0C 0A 0A 0A 52 3C"
              && SonyHeadset.frame(type: 0x01, seq: 1, payload: []) == [0x3E, 0x01, 0x01, 0, 0, 0, 0, 0x02, 0x3C]
              && SonyHeadset.decode(Array(sonyFrame.dropFirst().dropLast()))?.payload == SonyHeadset.setCurve([0, 0, 2, 0, 0, 0])
              && SonyHeadset.decode(Array(SonyHeadset.frame(type: 0x0C, seq: 1, payload: [0x3E, 0x3C, 0x3D]).dropFirst().dropLast()))?.payload == [0x3E, 0x3C, 0x3D]
              && SonyHeadset.curve([0x57, 0, 0xA0, 6, 10, 10, 12, 10, 10, 0]) == [0, 0, 2, 0, 0, -10], sonyHex)
        check("Sony EQ gate", !SonyHeadset.isSafePayload([0xF8, 0x09, 0x01]) && !SonyHeadset.isSafePayload([0x24, 0x03, 0x01])
              && !SonyHeadset.isSafePayload([0x58, 0x00, 0xA0, 0x06, 21, 0, 0, 0, 0, 0])
              && SonyHeadset.isSafePayload(SonyHeadset.setCurve([10, -10, 0, 0, 0, 0])), "only init, read and the manual curve")

        check("update versions", Updater.isNewer("1.1", than: "1.0") && Updater.isNewer("1.0.1", than: "1.0")
              && Updater.isNewer("1.10", than: "1.9") && !Updater.isNewer("1.0", than: "1.0.0")
              && !Updater.isNewer("0.9", than: "1.0"), "1.1 > 1.0, 1.0.1 > 1.0, 1.10 > 1.9, 1.0 = 1.0.0")
        check("beta versions", Updater.isNewer("2.8-beta.1", than: "2.7.1") && Updater.isNewer("2.8-beta.2", than: "2.8-beta.1")
              && Updater.isNewer("2.8", than: "2.8-beta.2") && !Updater.isNewer("2.8-beta.3", than: "2.8")
              && !Updater.isNewer("2.7", than: "2.8-beta.1"), "2.7.1 < 2.8-beta.1 < 2.8-beta.2 < 2.8")

        // Calibration: the reference offsets follow from the spec sheet, and the noise sits at a sane level.
        check("DT 990 PRO 250 Ω offset", ReferenceHeadphones.dt990Pro250.offset == 114.5, "\(ReferenceHeadphones.dt990Pro250.offset) dB")
        check("DT 990 PRO 80 Ω offset", ReferenceHeadphones.dt990Pro80.offset == 112, "\(ReferenceHeadphones.dt990Pro80.offset) dB")
        let fullScale = LevelMeter.dbfs(of: [sine(1000, amplitude: 1, seconds: 1, sampleRate: sr)])
        check("full-scale sine reads −3 dBFS", abs(fullScale + 3.01) < 0.05, String(format: "%.2f dBFS", fullScale))
        check("measured model offsets", DeviceProfile.knownOffset(name: "Bose QC Ultra 2 HP - INR") == 106
              && DeviceProfile.knownOffset(name: "Arctis Nova Pro Omni") == 100
              && DeviceProfile.knownOffset(name: "WH-1000XM5") == 105
              && DeviceProfile.knownOffset(name: "Sony XM5") == 105
              && DeviceProfile.knownOffset(name: "WF-1000XM5") == nil
              && DeviceProfile.knownOffset(name: "Beyer DT 990 Pro 250 Ohm") == 114.5
              && DeviceProfile.knownOffset(name: "DT 990 PRO 80 Ω") == 112,
              "Bose 106, Arctis 100, XM5 105, DT 990 114.5/112")
        check("match noise level", MatchPlayer.noiseLevel > -40 && MatchPlayer.noiseLevel < -10,
              String(format: "%.1f dBFS(A)", MatchPlayer.noiseLevel))

        // Decibel's own EQ: each point does what the curve shows, and a flat one does nothing.
        let rate = 48_000.0
        let peak = EQFilter.response(EQFilter.peak(1000, gain: 6, q: 1, rate: rate), at: 1000, rate: rate)
        let low = EQFilter.response(EQFilter.lowShelf(60, gain: -6, rate: rate), at: 20, rate: rate)
        let high = EQFilter.response(EQFilter.highShelf(15000, gain: 4, rate: rate), at: 20000, rate: rate)
        let flat = SoftwareEQ.Engine.bands([0, 0, 0, 0, 0, 0], sampleRate: rate)
            .map { EQFilter.response($0, at: 3000, rate: rate) }.map(abs).max() ?? 1
        check("software EQ filters", abs(peak - 6) < 0.05 && abs(low + 6) < 0.6 && abs(high - 4) < 0.6 && flat < 0.001,
              String(format: "peak %.2f, low shelf %.2f, high shelf %.2f, flat %.4f dB", peak, low, high, flat))
        check("software EQ devices",
              SoftwareEQ.isFor(name: "AirPods Pro", transport: .bluetooth, speakers: false)
              && SoftwareEQ.isFor(name: "Bose QC Ultra 2 HP - INR", transport: .bluetooth, speakers: false)
              && SoftwareEQ.isFor(name: "MacBook Pro Speakers", transport: .builtIn, speakers: true)
              && !SoftwareEQ.isFor(name: "WH-1000XM5", transport: .bluetooth, speakers: false),
              "speakers, AirPods, Bose; not Sony")

        let profilerJSON = #"{"SPBluetoothDataType":[{"device_not_connected":[{"WH-1000XM5":{"device_address":"80:99:E7:1C:41:62","device_firmwareVersion":"2.5.1","device_minorType":"Headset"}}]}]}"#
        let details = DeviceDetails.parse(Data(profilerJSON.utf8), address: "80:99:e7:1c:41:62")
        check("Bluetooth details", details?.firmware == "2.5.1" && details?.type == "Headset",
              "\(details?.type ?? "-") \(details?.firmware ?? "-")")

        // The meter hears the EQ: a bass boost lifts a low tone as much as the EQ does, a 1 kHz one not at all.
        func meterLevel(_ freq: Double, curve: MeterEQ.Curve?) -> Double {
            MeterEQ.set(curve)
            let rate = 48_000.0
            let tone = (0..<Int(rate * 2)).map { Float(0.25 * sin(2 * Double.pi * freq * Double($0) / rate)) }
            let meter = LevelMeter(sampleRate: rate, floorDBFS: -200)
            var levels: [Double] = []
            meter.onSecond = { if let l = $0 { levels.append(l) } }
            meter.process(frameCount: tone.count, channelCount: 1) { _, i in tone[i] }
            MeterEQ.set(nil)
            return levels.last ?? -200
        }
        let boost = MeterEQ.Curve(frequencies: SoftwareEQ.frequencies, gains: [10, 0, 0, 0, 0, 0])
        // As much as the EQ itself lifts each tone (a shelf gives half its gain at its corner).
        func eqGain(_ f: Double) -> Double {
            EQFilter.curve(boost.gains, frequencies: boost.frequencies, rate: 48_000)
                .map { EQFilter.response($0, at: f, rate: 48_000) }.reduce(0, +)
        }
        let bassLift = meterLevel(40, curve: boost) - meterLevel(40, curve: nil)
        let midLift = meterLevel(1000, curve: boost) - meterLevel(1000, curve: nil)
        check("meter hears the EQ", abs(bassLift - eqGain(40)) < 0.3 && bassLift > 6 && abs(midLift - eqGain(1000)) < 0.3,
              String(format: "40 Hz +%.1f dB (EQ +%.1f), 1 kHz %+.1f dB", bassLift, eqGain(40), midLift))

        print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
        return failures == 0
    }
}
