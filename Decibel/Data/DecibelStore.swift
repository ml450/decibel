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
        // Added in 5.2, for syncing between Macs: what changed when, what was deleted, the other Macs' listening.
        if !columns.contains("changed") { try db.execute("ALTER TABLE devices ADD COLUMN changed REAL NOT NULL DEFAULT 0") }
        if !historyColumns.contains("uuid") {
            try db.execute("ALTER TABLE loudness_history ADD COLUMN uuid TEXT")
            try db.execute("ALTER TABLE loudness_history ADD COLUMN changed REAL NOT NULL DEFAULT 0")
        }
        try db.execute("UPDATE loudness_history SET uuid = lower(hex(randomblob(16))) WHERE uuid IS NULL")
        try db.execute("""
            CREATE TABLE IF NOT EXISTS remote_minutes (
                machine    TEXT NOT NULL,
                ts         INTEGER NOT NULL,
                device_uid TEXT NOT NULL,
                avg_db     REAL NOT NULL,
                seconds    INTEGER NOT NULL,
                energy     REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS remote_minutes_machine_ts ON remote_minutes(machine, ts);
            CREATE VIEW IF NOT EXISTS all_minutes AS
                SELECT ts, device_uid, avg_db, seconds, energy FROM minutes
                UNION ALL SELECT ts, device_uid, avg_db, seconds, energy FROM remote_minutes;
            CREATE TABLE IF NOT EXISTS sync_settings (
                key     TEXT PRIMARY KEY,
                value   TEXT NOT NULL,   -- as in settings; empty = not set
                changed REAL NOT NULL    -- unix seconds; 0 = from before syncing
            );
            CREATE TABLE IF NOT EXISTS deletions (
                key TEXT PRIMARY KEY,    -- "device|uid", "minutes|start|end|uid", "history|uuid"
                at  REAL NOT NULL
            );
            """)
    }

    /// Bumped by every change to devices, measurements or deletions, so syncing knows when to write.
    private(set) var revision = 0

    // MARK: Loudness history

    /// Saves a measurement; one that already has an id is updated in place (a resumed measurement).
    @discardableResult
    func save(_ e: LoudnessEntry) throws -> Int64 {
        let opt: (Double?) -> SQLValue = { $0.map { .double($0) } ?? .null }
        let values: [SQLValue] = [.double(e.started.timeIntervalSince1970), .text(e.title), e.source.map { .text($0) } ?? .null,
                                  .double(e.integrated), opt(e.truePeak), opt(e.range), .double(e.seconds), .double(e.target),
                                  e.curve.map { .text($0.encoded) } ?? .null]
        revision += 1
        let now = SQLValue.double(Date().timeIntervalSince1970)
        if let id = e.id {
            try db.run("""
                UPDATE loudness_history SET started = ?, title = ?, source = ?, integrated = ?, true_peak = ?,
                range_lu = ?, seconds = ?, target = ?, curve = ?, changed = ? WHERE id = ?
                """, values + [now, .int(id)])
            return id
        }
        try db.run("""
            INSERT INTO loudness_history (started, title, source, integrated, true_peak, range_lu, seconds, target, curve,
                                          changed, uuid)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, lower(hex(randomblob(16))))
            """, values + [now])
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
        revision += 1
        try db.run("UPDATE loudness_history SET hidden = ?, changed = ? WHERE id = ?",
                   [.int(hidden ? 1 : 0), .double(Date().timeIntervalSince1970), .int(id)])
    }

    func renameLoudness(id: Int64, title: String) throws {
        revision += 1
        try db.run("UPDATE loudness_history SET title = ?, changed = ? WHERE id = ?",
                   [.text(title), .double(Date().timeIntervalSince1970), .int(id)])
    }

    func deleteLoudness(id: Int64) throws {
        try db.run("INSERT OR REPLACE INTO deletions (key, at) SELECT 'history|' || uuid, ? FROM loudness_history WHERE id = ?",
                   [.double(Date().timeIntervalSince1970), .int(id)])
        try db.run("DELETE FROM loudness_history WHERE id = ?", [.int(id)])
        revision += 1
    }

    func clearLoudnessHistory() throws {
        try db.run("INSERT OR REPLACE INTO deletions (key, at) SELECT 'history|' || uuid, ? FROM loudness_history",
                   [.double(Date().timeIntervalSince1970)])
        try db.run("DELETE FROM loudness_history")
        revision += 1
    }

    // MARK: Settings kept with the history

    /// Per-device settings that belong with the listening: they live in UserDefaults (which Uninstall
    /// clears) and are copied here, so keeping the history keeps them too.
    /// Everything the user has set up. UserDefaults already outlives updates; this copy brings it all back
    /// after Uninstall (keeping history) or on a new Mac with the old database. A new setting belongs here.
    static let keptSettings = ["deviceDefaultOffsets", "deviceImpedances", "deviceSymbols",
                               "jackOutputs", "jackCurrent", "syncHiddenMacs", "calibrationReference", "gameHubEQ",
                               "gameHubEQPreset", "gameHubEQManual", "gameHubEQSaved", "gameHubAttenuation",
                               // Settings
                               "showLevelInMenuBar", "openCombo", "pinCombo", "AppleLanguages",
                               "accent", "customHue", "customSaturation", "safeHue", "safeSaturation", "safePickHue",
                               // Hearing and Loudness
                               "musicApp", "homeCardOrder", "hiddenNearbyBluetooth", "forgottenPairedBluetooth",
                               "loudnessTarget", "loudnessSource", "customLoudnessTargets",
                               // Syncing: whose listening from before counts
                               "syncEarlierListening"] + Equalizer.keys("sony")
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

    /// `byUser`: set up by hand (calibrated, renamed, hidden…), which is what syncing carries to the other
    /// Macs; a profile made or renamed automatically keeps its old time, so it never wins over one set up.
    func save(_ p: DeviceProfile, byUser: Bool = true, changed: Double? = nil) throws {
        let at = changed ?? (byUser ? Date().timeIntervalSince1970 : 0)
        try db.run("""
            INSERT INTO devices (uid, name, transport, kind, offset_db, calibrated, custom_name, hidden, changed)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(uid) DO UPDATE SET name = excluded.name, transport = excluded.transport,
                kind = excluded.kind, offset_db = excluded.offset_db, calibrated = excluded.calibrated,
                custom_name = excluded.custom_name, hidden = excluded.hidden,
                changed = max(changed, excluded.changed)
            """, [.text(p.uid), .text(p.name), .text(p.transport.rawValue), .text(p.kind.rawValue),
                  .double(p.offset), .int(p.calibrated ? 1 : 0), p.customName.map { .text($0) } ?? .null,
                  .int(p.hidden ? 1 : 0), .double(at)])
        if byUser || changed != nil { revision += 1 }
    }

    /// Forgets a device: its profile and every minute listened on it.
    func deleteDevice(_ uid: String, at: Double = Date().timeIntervalSince1970, record: Bool = true) throws {
        try db.run("DELETE FROM minutes WHERE device_uid = ? AND ts < ?", [.text(uid), .double(at)])
        try db.run("DELETE FROM remote_minutes WHERE device_uid = ? AND ts < ?", [.text(uid), .double(at)])
        try db.run("DELETE FROM devices WHERE uid = ? AND changed <= ?", [.text(uid), .double(at)])
        if record { try db.run("INSERT OR REPLACE INTO deletions (key, at) VALUES (?, ?)", [.text("device|" + uid), .double(at)]) }
        revision += 1
    }

    /// Forgets the listening in a stretch of time (a bar on the chart), on one device or all of them.
    /// Only what was listened to before `at` (the moment it was deleted, on this Mac or another).
    func deleteMinutes(in interval: DateInterval, device: String? = nil,
                       at: Double = Date().timeIntervalSince1970, record: Bool = true) throws {
        let start = Int64(interval.start.timeIntervalSince1970), end = Int64(interval.end.timeIntervalSince1970)
        var params: [SQLValue] = [.int(start), .int(end), .double(at)]
        if let device { params.append(.text(device)) }
        let filter = "ts >= ? AND ts < ? AND ts < ?\(device == nil ? "" : " AND device_uid = ?")"
        try db.run("DELETE FROM minutes WHERE " + filter, params)
        try db.run("DELETE FROM remote_minutes WHERE " + filter, params)
        if record {
            try db.run("INSERT OR REPLACE INTO deletions (key, at) VALUES (?, ?)",
                       [.text("minutes|\(start)|\(end)|\(device ?? "")"), .double(at)])
        }
        revision += 1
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
            FROM all_minutes WHERE ts >= ? AND ts < ? AND avg_db >= \(Self.audibleFloor)\(device == nil ? "" : " AND device_uid = ?")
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
        try db.query("SELECT DISTINCT device_uid FROM all_minutes WHERE avg_db >= \(Self.audibleFloor)", []) { r in
            uids.insert(r.string(0))
        }
        return uids
    }

    /// When listening was first recorded (nil = never); scrolling back stops there.
    func firstListening() throws -> Date? {
        var first: Date?
        try db.query("SELECT MIN(ts) FROM all_minutes WHERE avg_db >= \(Self.audibleFloor)", []) { r in
            let ts = r.int(0)
            if ts > 0 { first = Date(timeIntervalSince1970: TimeInterval(ts)) }
        }
        return first
    }

    /// Rolling 7-day dose (1.0 = 80 dB(A) for 40 h, 3 dB exchange rate).
    func weeklyDose(now: Date = Date()) throws -> Double {
        var dose = 0.0
        try db.query("SELECT seconds, avg_db FROM all_minutes WHERE ts >= ? AND avg_db >= \(Self.audibleFloor)",
                     [.int(Int64(now.timeIntervalSince1970 - 7 * 86_400))]) { r in
            dose += Dose.fraction(seconds: Double(r.int(0)), db: r.double(1))
        }
        return dose
    }
}

// MARK: Syncing between Macs

extension DecibelStore {
    /// Months are counted in UTC for syncing, so both Macs cut the listening into the same files.
    static func monthRange(_ month: String) -> (start: Int64, end: Int64)? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let parts = month.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2, let start = cal.date(from: DateComponents(year: parts[0], month: parts[1], day: 1)),
              let end = cal.date(byAdding: .month, value: 1, to: start) else { return nil }
        return (Int64(start.timeIntervalSince1970), Int64(end.timeIntervalSince1970))
    }

    static func month(of ts: Int64) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month], from: Date(timeIntervalSince1970: TimeInterval(ts)))
        return String(format: "%04d-%02d", c.year ?? 1970, c.month ?? 1)
    }

    /// The months this Mac has listening in.
    func ownMonths() throws -> [String] {
        var months: Set<String> = []
        try db.query("SELECT DISTINCT (ts / 86400) FROM minutes") { r in months.insert(Self.month(of: r.int(0) * 86_400)) }
        return months.sorted()
    }

    /// Changes whenever a month's own listening does (cheap to ask every few minutes).
    func ownMonthSignature(_ month: String) throws -> String {
        guard let (start, end) = Self.monthRange(month) else { return "" }
        var sig = ""
        try db.query("SELECT COUNT(*), TOTAL(energy), TOTAL(seconds) FROM minutes WHERE ts >= ? AND ts < ?",
                     [.int(start), .int(end)]) { r in sig = "\(r.int(0))|\(r.double(1))|\(r.double(2))" }
        return sig
    }

    func ownMinutes(_ month: String) throws -> SyncMinutes {
        guard let (start, end) = Self.monthRange(month) else { return SyncMinutes(devices: [], rows: []) }
        var devices: [String] = [], index: [String: Int] = [:], rows: [[Double]] = []
        try db.query("SELECT ts, device_uid, avg_db, seconds, energy FROM minutes WHERE ts >= ? AND ts < ? ORDER BY ts",
                     [.int(start), .int(end)]) { r in
            let uid = r.string(1)
            let i = index[uid] ?? { devices.append(uid); index[uid] = devices.count - 1; return devices.count - 1 }()
            rows.append([Double(r.int(0)), Double(i), r.double(2), Double(r.int(3)), r.double(4)])
        }
        return SyncMinutes(devices: devices, rows: rows)
    }

    /// Another Mac's listening in one month, in place of what came from it before.
    func replaceRemoteMinutes(machine: String, month: String, _ m: SyncMinutes) throws {
        guard let (start, end) = Self.monthRange(month) else { return }
        try db.transaction {
            try db.run("DELETE FROM remote_minutes WHERE machine = ? AND ts >= ? AND ts < ?",
                       [.text(machine), .int(start), .int(end)])
            for row in m.rows where row.count == 5 {
                let i = Int(row[1])
                guard m.devices.indices.contains(i) else { continue }
                try db.run("INSERT INTO remote_minutes (machine, ts, device_uid, avg_db, seconds, energy) VALUES (?, ?, ?, ?, ?, ?)",
                           [.text(machine), .int(Int64(row[0])), .text(m.devices[i]), .double(row[2]),
                            .int(Int64(row[3])), .double(row[4])])
            }
        }
    }

    /// Syncing turned off: only this Mac's own listening is left.
    func forgetRemoteMinutes() throws { try db.run("DELETE FROM remote_minutes") }

    /// The other Macs whose listening is here.
    func remoteMachines() throws -> [String] {
        var out: [String] = []
        try db.query("SELECT DISTINCT machine FROM remote_minutes", []) { out.append($0.string(0)) }
        return out
    }

    /// Syncing turned off: what was last seen of each setting is forgotten, so turning it on again starts over.
    func forgetSyncSettings() throws { try db.run("DELETE FROM sync_settings") }

    /// A paired Mac forgotten: its listening goes.
    func forgetRemoteMinutes(machine: String) throws {
        try db.run("DELETE FROM remote_minutes WHERE machine = ?", [.text(machine)])
    }

    /// Which Mac's listening from before `before` counts: nil = every Mac's, added up. After it, all of it does.
    func setEarlierListening(keep: String?, before: Double, me: String) throws {
        let columns = "ts, device_uid, avg_db, seconds, energy"
        var own = "", remote = ""
        if let keep {
            let id = keep.filter { $0.isHexDigit || $0 == "-" }
            let after = "ts >= \(Int64(before))"
            if id != me { own = " WHERE " + after }
            remote = " WHERE machine = '\(id)' OR " + after
        }
        try db.execute("""
            DROP VIEW IF EXISTS all_minutes;
            CREATE VIEW all_minutes AS
                SELECT \(columns) FROM minutes\(own)
                UNION ALL SELECT \(columns) FROM remote_minutes\(remote);
            """)
    }

    /// "Start from this Mac": its synced settings and devices count as changed now, so the others take them.
    func claimAll(at now: Double = Date().timeIntervalSince1970) throws {
        try db.run("UPDATE sync_settings SET changed = ?", [.double(now)])
        try db.run("UPDATE devices SET changed = ? WHERE transport != 'builtIn'", [.double(now)])
        revision += 1
    }

    // Settings

    /// The synced settings as last seen here, with when each last changed.
    func syncSettings() throws -> [String: SyncValue] {
        var out: [String: SyncValue] = [:]
        try db.query("SELECT key, value, changed FROM sync_settings") { r in
            out[r.string(0)] = SyncValue(value: r.string(1), changed: r.double(2))
        }
        return out
    }

    /// This Mac's values now: one that differs from the last seen was changed here, just now. One seen for
    /// the first time counts as from before syncing (0), so a Mac that joins takes the others' settings.
    @discardableResult
    func recordLocalSettings(_ values: [String: String]) throws -> Bool {
        let known = try syncSettings()
        var changed = false
        let now = Date().timeIntervalSince1970
        for (key, value) in values where known[key]?.value != value {
            try setSyncSetting(key, SyncValue(value: value, changed: known[key] == nil ? 0 : now))
            changed = true
        }
        return changed
    }

    func setSyncSetting(_ key: String, _ v: SyncValue) throws {
        try db.run("INSERT OR REPLACE INTO sync_settings (key, value, changed) VALUES (?, ?, ?)",
                   [.text(key), .text(v.value), .double(v.changed)])
    }

    // Devices

    /// Profiles worth carrying to another Mac: not the Mac's own speakers or jack (they differ per Mac).
    func syncDevices() throws -> [SyncDevice] {
        var out: [SyncDevice] = []
        try db.query("""
            SELECT uid, name, transport, kind, offset_db, calibrated, coalesce(custom_name, ''), hidden, changed
            FROM devices WHERE transport != 'builtIn'
            """) { r in
            out.append(SyncDevice(uid: r.string(0), name: r.string(1), transport: r.string(2), kind: r.string(3),
                                  offset: r.double(4), calibrated: r.int(5) != 0, customName: r.string(6),
                                  hidden: r.int(7) != 0, changed: r.double(8)))
        }
        return out
    }

    /// Takes another Mac's profile if it was set up later (or, both from before syncing, if that Mac synced first).
    /// `force`: taken whatever its date (the user chose to start from that Mac).
    func apply(_ d: SyncDevice, theirsFirst: Bool, force: Bool = false) throws -> Bool {
        guard d.transport != "builtIn" else { return false }
        var local: Double?
        try db.query("SELECT changed FROM devices WHERE uid = ?", [.text(d.uid)]) { local = $0.double(0) }
        var deleted: Double?
        try db.query("SELECT at FROM deletions WHERE key = ?", [.text("device|" + d.uid)]) { deleted = $0.double(0) }
        if let deleted, deleted >= d.changed { return false }
        if !force, let local, !(d.changed > local || (d.changed == local && theirsFirst)) { return false }
        let p = DeviceProfile(uid: d.uid, name: d.name, transport: Transport(rawValue: d.transport) ?? .other,
                              kind: DeviceKind(rawValue: d.kind) ?? .externalSpeakers, offset: d.offset,
                              calibrated: d.calibrated, customName: d.customName.isEmpty ? nil : d.customName,
                              hidden: d.hidden)
        try db.run("""
            INSERT INTO devices (uid, name, transport, kind, offset_db, calibrated, custom_name, hidden, changed)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(uid) DO UPDATE SET name = excluded.name, transport = excluded.transport,
                kind = excluded.kind, offset_db = excluded.offset_db, calibrated = excluded.calibrated,
                custom_name = excluded.custom_name, hidden = excluded.hidden, changed = excluded.changed
            """, [.text(p.uid), .text(p.name), .text(p.transport.rawValue), .text(p.kind.rawValue),
                  .double(p.offset), .int(p.calibrated ? 1 : 0), p.customName.map { .text($0) } ?? .null,
                  .int(p.hidden ? 1 : 0), .double(d.changed)])
        revision += 1
        return true
    }

    // Loudness measurements

    func syncHistory() throws -> [SyncEntry] {
        var out: [SyncEntry] = []
        try db.query("""
            SELECT uuid, started, title, coalesce(source, ''), source IS NULL, integrated, coalesce(true_peak, 0),
                   true_peak IS NULL, coalesce(range_lu, 0), range_lu IS NULL, seconds, target, hidden,
                   coalesce(curve, ''), changed
            FROM loudness_history
            """) { r in
            out.append(SyncEntry(uuid: r.string(0), started: r.double(1), title: r.string(2),
                                 source: r.int(4) == 1 ? nil : r.string(3), integrated: r.double(5),
                                 truePeak: r.int(7) == 1 ? nil : r.double(6), range: r.int(9) == 1 ? nil : r.double(8),
                                 seconds: r.double(10), target: r.double(11), hidden: r.int(12) != 0,
                                 curve: r.string(13), changed: r.double(14)))
        }
        return out
    }

    func apply(_ e: SyncEntry) throws -> Bool {
        var deleted = false
        try db.query("SELECT 1 FROM deletions WHERE key = ?", [.text("history|" + e.uuid)]) { _ in deleted = true }
        if deleted { return false }
        var local: Double?
        try db.query("SELECT changed FROM loudness_history WHERE uuid = ?", [.text(e.uuid)]) { local = $0.double(0) }
        if let local, e.changed <= local { return false }
        let opt: (Double?) -> SQLValue = { $0.map { .double($0) } ?? .null }
        let values: [SQLValue] = [.double(e.started), .text(e.title), e.source.map { .text($0) } ?? .null,
                                  .double(e.integrated), opt(e.truePeak), opt(e.range), .double(e.seconds), .double(e.target),
                                  .int(e.hidden ? 1 : 0), e.curve.isEmpty ? .null : .text(e.curve), .double(e.changed)]
        if local != nil {
            try db.run("""
                UPDATE loudness_history SET started = ?, title = ?, source = ?, integrated = ?, true_peak = ?,
                range_lu = ?, seconds = ?, target = ?, hidden = ?, curve = ?, changed = ? WHERE uuid = ?
                """, values + [.text(e.uuid)])
        } else {
            try db.run("""
                INSERT INTO loudness_history (started, title, source, integrated, true_peak, range_lu, seconds, target,
                                              hidden, curve, changed, uuid)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, values + [.text(e.uuid)])
        }
        revision += 1
        return true
    }

    // Deletions

    func deletions() throws -> [String: Double] {
        var out: [String: Double] = [:]
        try db.query("SELECT key, at FROM deletions") { r in out[r.string(0)] = r.double(1) }
        return out
    }

    /// Something deleted on another Mac: delete it here too, once.
    func apply(deletion key: String, at: Double) throws -> Bool {
        var known: Double?
        try db.query("SELECT at FROM deletions WHERE key = ?", [.text(key)]) { known = $0.double(0) }
        if let known, known >= at { return false }
        let parts = key.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        switch parts.first {
        case "device" where parts.count == 2:
            try deleteDevice(parts[1], at: at, record: false)
        case "minutes" where parts.count == 4:
            guard let start = Double(parts[1]), let end = Double(parts[2]) else { return false }
            try deleteMinutes(in: DateInterval(start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end)),
                              device: parts[3].isEmpty ? nil : parts[3], at: at, record: false)
        case "history" where parts.count == 2:
            try db.run("DELETE FROM loudness_history WHERE uuid = ? AND changed <= ?", [.text(parts[1]), .double(at)])
        default:
            return false
        }
        try db.run("INSERT OR REPLACE INTO deletions (key, at) VALUES (?, ?)", [.text(key), .double(at)])
        revision += 1
        return true
    }
}
