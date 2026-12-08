import Foundation

/// Per-minute listening log and device profiles in ~/Library/Application Support/Decibel/decibel.sqlite.
final class DecibelStore {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Decibel", isDirectory: true)
    }

    /// Moves data recorded under the app's previous name ("Hearing") to the new location, once.
    static func migrateLegacyDirectory() {
        let fm = FileManager.default
        let legacy = defaultDirectory.deletingLastPathComponent().appendingPathComponent("Hearing", isDirectory: true)
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: defaultDirectory.path) else { return }
        do {
            try fm.moveItem(at: legacy, to: defaultDirectory)
            for suffix in ["", "-wal", "-shm"] {
                let old = defaultDirectory.appendingPathComponent("hearing.sqlite" + suffix)
                if fm.fileExists(atPath: old.path) {
                    try fm.moveItem(at: old, to: defaultDirectory.appendingPathComponent("decibel.sqlite" + suffix))
                }
            }
        } catch {
            log.error("Migrating data failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Estimates below this are inaudible and left out (older versions logged some).
    static let audibleFloor = 0.0

    let url: URL
    private let db: SQLiteDB

    init(directory: URL = DecibelStore.defaultDirectory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("decibel.sqlite")
        db = try SQLiteDB(path: url.path)
        try db.execute("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS devices (
                uid        TEXT PRIMARY KEY,
                name       TEXT NOT NULL,
                transport  TEXT NOT NULL,
                kind       TEXT NOT NULL,
                offset_db  REAL NOT NULL,
                calibrated INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS minutes (
                ts         INTEGER NOT NULL,  -- minute start, unix seconds
                device_uid TEXT NOT NULL,
                avg_db     REAL NOT NULL,     -- Leq dB(A) for the minute
                seconds    INTEGER NOT NULL,  -- seconds with sound above the silence floor
                energy     REAL NOT NULL,     -- seconds * 10^(avg_db/10), for fast aggregation
                PRIMARY KEY (ts, device_uid)
            );
            CREATE INDEX IF NOT EXISTS minutes_device_ts ON minutes(device_uid, ts);
            CREATE TABLE IF NOT EXISTS settings (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL      -- a binary property list, base64
            );
            """)
        // Added in 2.8; older versions ignore the extra columns.
        var columns: Set<String> = []
        try db.query("PRAGMA table_info(devices)") { r in columns.insert(r.string(1)) }
        if !columns.contains("custom_name") { try db.execute("ALTER TABLE devices ADD COLUMN custom_name TEXT") }
        if !columns.contains("hidden") { try db.execute("ALTER TABLE devices ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0") }
        // Added in 4.3.
        try db.execute("""
            CREATE TABLE IF NOT EXISTS loudness_history (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                started    REAL NOT NULL,     -- unix seconds
                title      TEXT NOT NULL,
                source     TEXT,              -- an app's name, NULL = all apps
                integrated REAL NOT NULL,
                true_peak  REAL,
                range_lu   REAL,
                seconds    REAL NOT NULL,
                target     REAL NOT NULL
            );
            """)
        var historyColumns: Set<String> = []
        try db.query("PRAGMA table_info(loudness_history)") { r in historyColumns.insert(r.string(1)) }
        if !historyColumns.contains("hidden") {
            try db.execute("ALTER TABLE loudness_history ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0")
        }
        if !historyColumns.contains("curve") { try db.execute("ALTER TABLE loudness_history ADD COLUMN curve TEXT") }
    }

    // MARK: Loudness history

    /// Saves a measurement; one that already has an id is updated in place (a resumed measurement).
    @discardableResult
    func save(_ e: LoudnessEntry) throws -> Int64 {
        let opt: (Double?) -> SQLValue = { $0.map { .double($0) } ?? .null }
        let values: [SQLValue] = [.double(e.started.timeIntervalSince1970), .text(e.title), e.source.map { .text($0) } ?? .null,
                                  .double(e.integrated), opt(e.truePeak), opt(e.range), .double(e.seconds), .double(e.target),
                                  e.curve.map { .text($0.encoded) } ?? .null]
        if let id = e.id {
            try db.run("""
                UPDATE loudness_history SET started = ?, title = ?, source = ?, integrated = ?, true_peak = ?,
                range_lu = ?, seconds = ?, target = ?, curve = ? WHERE id = ?
                """, values + [.int(id)])
            return id
        }
        try db.run("""
            INSERT INTO loudness_history (started, title, source, integrated, true_peak, range_lu, seconds, target, curve)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, values)
        var id: Int64 = 0
        try db.query("SELECT last_insert_rowid()") { id = $0.int(0) }
        return id
    }

    /// Newest first.
    func loudnessHistory(limit: Int = 200) throws -> [LoudnessEntry] {
        var out: [LoudnessEntry] = []
        try db.query("""
            SELECT id, started, title, source, integrated, true_peak, range_lu, seconds, target,
                   source IS NULL, true_peak IS NULL, range_lu IS NULL, hidden, coalesce(curve, '')
            FROM loudness_history ORDER BY started DESC LIMIT \(limit)
            """) { r in
            out.append(LoudnessEntry(id: r.int(0), started: Date(timeIntervalSince1970: r.double(1)), title: r.string(2),
                                     source: r.int(9) == 1 ? nil : r.string(3), integrated: r.double(4),
                                     truePeak: r.int(10) == 1 ? nil : r.double(5), range: r.int(11) == 1 ? nil : r.double(6),
                                     seconds: r.double(7), target: r.double(8), hidden: r.int(12) != 0, curve: LoudnessCurve(encoded: r.string(13))))
        }
        return out
    }

    func setLoudnessHidden(id: Int64, _ hidden: Bool) throws {
        try db.run("UPDATE loudness_history SET hidden = ? WHERE id = ?", [.int(hidden ? 1 : 0), .int(id)])
    }

    func renameLoudness(id: Int64, title: String) throws {
        try db.run("UPDATE loudness_history SET title = ? WHERE id = ?", [.text(title), .int(id)])
    }

    func deleteLoudness(id: Int64) throws {
        try db.run("DELETE FROM loudness_history WHERE id = ?", [.int(id)])
    }

    func clearLoudnessHistory() throws {
        try db.run("DELETE FROM loudness_history")
    }

    // MARK: Settings kept with the history

    /// Per-device settings that belong with the listening: they live in UserDefaults (which Uninstall
    /// clears) and are copied here, so keeping the history keeps them too.
    /// Everything the user has set up. UserDefaults already outlives updates; this copy brings it all back
    /// after Uninstall (keeping history) or on a new Mac with the old database. A new setting belongs here.
    static let keptSettings = ["deviceDefaultOffsets", "deviceImpedances", "deviceSymbols",
                               "jackOutputs", "jackCurrent", "calibrationReference", "gameHubEQ",
                               "gameHubEQPreset", "gameHubEQManual", "gameHubEQSaved", "gameHubAttenuation",
                               // Settings
                               "showLevelInMenuBar", "openCombo", "pinCombo", "AppleLanguages",
                               "accent", "customHue", "customSaturation", "safeHue", "safeSaturation", "safePickHue",
                               // Hearing and Loudness
                               "homeCardOrder", "hiddenNearbyBluetooth", "forgottenPairedBluetooth",
                               "loudnessTarget", "loudnessSource", "customLoudnessTargets"] + Equalizer.keys("sony")
    private var settingsObserver: NSObjectProtocol?
    private var lastSaved: [String: String] = [:]

    /// Puts back what's missing from UserDefaults (after Uninstall, or on a new Mac with the old
    /// database). Before anything reads them.
    func restoreSettings(into defaults: UserDefaults = .standard) {
        var keys = Self.keptSettings
        try? db.query("SELECT key FROM settings WHERE key LIKE ?", [.text(SoftwareEQ.keyPrefix + "%")]) { r in keys.append(r.string(0)) }
        for key in keys where defaults.object(forKey: key) == nil {
            var text: String?
            try? db.query("SELECT value FROM settings WHERE key = ?", [.text(key)]) { r in text = r.string(0) }
            guard let text, let data = Data(base64Encoded: text),
                  let value = try? PropertyListSerialization.propertyList(from: data, format: nil) else { continue }
            defaults.set(value, forKey: key)
        }
    }

    /// Copies the kept settings in, now and whenever UserDefaults changes.
    func keepSettings(from defaults: UserDefaults = .standard) {
        saveSettings(from: defaults)
        guard settingsObserver == nil else { return }
        settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                                                  object: defaults, queue: .main) { [weak self] _ in
            self?.saveSettings(from: defaults)
        }
    }

    func saveSettings(from defaults: UserDefaults = .standard) {
        // Decibel's own EQ keeps a curve per device, under keys of their own.
        // Those already kept count too, so one removed from UserDefaults is removed here as well.
        var perDevice = Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(SoftwareEQ.keyPrefix) })
        try? db.query("SELECT key FROM settings WHERE key LIKE ?", [.text(SoftwareEQ.keyPrefix + "%")]) { r in perDevice.insert(r.string(0)) }
        for key in Self.keptSettings + perDevice.sorted() {
            let text = defaults.object(forKey: key)
                .flatMap { try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0) }?
                .base64EncodedString()
            guard lastSaved[key] != text else { continue }
            do {
                if let text {
                    try db.run("INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                               [.text(key), .text(text)])
                } else {
                    try db.run("DELETE FROM settings WHERE key = ?", [.text(key)])
                }
                lastSaved[key] = text
            } catch {
                log.error("Saving setting \(key, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Devices

    func devices() throws -> [DeviceProfile] {
        var out: [DeviceProfile] = []
        try db.query("SELECT uid, name, transport, kind, offset_db, calibrated, custom_name, hidden FROM devices") { r in
            let custom = r.string(6)
            out.append(DeviceProfile(uid: r.string(0), name: r.string(1),
                                     transport: Transport(rawValue: r.string(2)) ?? .other,
                                     kind: DeviceKind(rawValue: r.string(3)) ?? .externalSpeakers,
                                     offset: r.double(4), calibrated: r.int(5) != 0,
                                     customName: custom.isEmpty ? nil : custom, hidden: r.int(7) != 0))
        }
        return out
    }

    func save(_ p: DeviceProfile) throws {
        try db.run("""
            INSERT INTO devices (uid, name, transport, kind, offset_db, calibrated, custom_name, hidden)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(uid) DO UPDATE SET name = excluded.name, transport = excluded.transport,
                kind = excluded.kind, offset_db = excluded.offset_db, calibrated = excluded.calibrated,
                custom_name = excluded.custom_name, hidden = excluded.hidden
            """, [.text(p.uid), .text(p.name), .text(p.transport.rawValue), .text(p.kind.rawValue),
                  .double(p.offset), .int(p.calibrated ? 1 : 0), p.customName.map { .text($0) } ?? .null,
                  .int(p.hidden ? 1 : 0)])
    }

    /// Forgets a device: its profile and every minute listened on it.
    func deleteDevice(_ uid: String) throws {
        try db.run("DELETE FROM minutes WHERE device_uid = ?", [.text(uid)])
        try db.run("DELETE FROM devices WHERE uid = ?", [.text(uid)])
    }

    /// Forgets the listening in a stretch of time (a bar on the chart), on one device or all of them.
    func deleteMinutes(in interval: DateInterval, device: String? = nil) throws {
        var params: [SQLValue] = [.int(Int64(interval.start.timeIntervalSince1970)),
                                  .int(Int64(interval.end.timeIntervalSince1970))]
        if let device { params.append(.text(device)) }
        try db.run("DELETE FROM minutes WHERE ts >= ? AND ts < ?\(device == nil ? "" : " AND device_uid = ?")", params)
    }

    // MARK: Minutes

    struct MinuteKey: Hashable {
        let minute: Int64
        let uid: String
    }

    /// Adds seconds/energy to existing minute rows (safe to call with partial minutes).
    func add(_ entries: [MinuteKey: LevelAccumulator]) throws {
        guard !entries.isEmpty else { return }
        try db.transaction {
            for (key, acc) in entries where acc.seconds > 0 {
                var total = acc
                try db.query("SELECT seconds, energy FROM minutes WHERE ts = ? AND device_uid = ?",
                             [.int(key.minute), .text(key.uid)]) { r in
                    total.add(seconds: Double(r.int(0)), energy: r.double(1))
                }
                try db.run("INSERT OR REPLACE INTO minutes (ts, device_uid, avg_db, seconds, energy) VALUES (?, ?, ?, ?, ?)",
                           [.int(key.minute), .text(key.uid), .double(total.leq ?? 0),
                            .int(Int64(total.seconds.rounded())), .double(total.energy)])
            }
        }
    }

    /// `device`: only that device's listening (its own chart on the device page).
    func summary(for range: TimeRange, offset: Int = 0, now: Date = Date(),
                 calendar: Calendar = .current, device: String? = nil) throws -> RangeSummary {
        let interval = range.interval(now: now, offset: offset, calendar: calendar)
        var buckets: [Date: LevelAccumulator] = [:]
        var devices: [String: LevelAccumulator] = [:]
        var bucketDevices: [Date: [String: LevelAccumulator]] = [:]
        var total = LevelAccumulator()

        // Pre-aggregate to 15-minute slots (every time zone offset is a multiple of 15 min).
        var params: [SQLValue] = [.int(Int64(interval.start.timeIntervalSince1970)),
                                        .int(Int64(interval.end.timeIntervalSince1970))]
        if let device { params.append(.text(device)) }
        try db.query("""
            SELECT (ts / 900) * 900 AS slot, device_uid, SUM(seconds), SUM(energy)
            FROM minutes WHERE ts >= ? AND ts < ? AND avg_db >= \(Self.audibleFloor)\(device == nil ? "" : " AND device_uid = ?")
            GROUP BY slot, device_uid
            """, params) { r in
            let date = Date(timeIntervalSince1970: TimeInterval(r.int(0)))
            let start = calendar.dateInterval(of: range.bucket, for: date)?.start ?? date
            let uid = r.string(1)
            let s = Double(r.int(2)), e = r.double(3)
            buckets[start, default: .init()].add(seconds: s, energy: e)
            devices[uid, default: .init()].add(seconds: s, energy: e)
            bucketDevices[start, default: [:]][uid, default: .init()].add(seconds: s, energy: e)
            total.add(seconds: s, energy: e)
        }

        return RangeSummary(
            interval: interval,
            seconds: total.seconds,
            avgDB: total.leq,
            buckets: buckets.compactMap { date, acc in acc.leq.map { Bucket(start: date, seconds: acc.seconds, avgDB: $0) } }
                .sorted { $0.start < $1.start },
            devices: devices.compactMapValues(Self.usage),
            bucketDevices: bucketDevices.mapValues { $0.compactMapValues(Self.usage) })
    }

    private static func usage(_ acc: LevelAccumulator) -> DeviceUsage? {
        acc.leq.map { DeviceUsage(seconds: acc.seconds, avgDB: $0) }
    }

    /// Every device that has ever been listened on.
    func devicesEverUsed() throws -> Set<String> {
        var uids: Set<String> = []
        try db.query("SELECT DISTINCT device_uid FROM minutes WHERE avg_db >= \(Self.audibleFloor)", []) { r in
            uids.insert(r.string(0))
        }
        return uids
    }

    /// When listening was first recorded (nil = never); scrolling back stops there.
    func firstListening() throws -> Date? {
        var first: Date?
        try db.query("SELECT MIN(ts) FROM minutes WHERE avg_db >= \(Self.audibleFloor)", []) { r in
            let ts = r.int(0)
            if ts > 0 { first = Date(timeIntervalSince1970: TimeInterval(ts)) }
        }
        return first
    }

    /// Rolling 7-day dose (1.0 = 80 dB(A) for 40 h, 3 dB exchange rate).
    func weeklyDose(now: Date = Date()) throws -> Double {
        var dose = 0.0
        try db.query("SELECT seconds, avg_db FROM minutes WHERE ts >= ? AND avg_db >= \(Self.audibleFloor)",
                     [.int(Int64(now.timeIntervalSince1970 - 7 * 86_400))]) { r in
            dose += Dose.fraction(seconds: Double(r.int(0)), db: r.double(1))
        }
        return dose
    }
}
