import Foundation

/// Settings saved as JSON are written with sorted keys, so the same value is always the same bytes
/// (otherwise two synced Macs would keep taking each other's "changes").
extension JSONEncoder {
    static var stable: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return e
    }
}

struct SyncValue: Codable, Equatable {
    var value: String     // a binary property list, base64; empty = not set
    var changed: Double   // unix seconds; 0 = from before syncing
}

struct SyncDevice: Codable {
    var uid, name, transport, kind: String
    var offset: Double
    var calibrated: Bool
    var customName: String
    var hidden: Bool
    var changed: Double
}

struct SyncEntry: Codable {
    var uuid: String
    var started: Double
    var title: String
    var source: String?
    var integrated: Double
    var truePeak: Double?
    var range: Double?
    var seconds, target: Double
    var hidden: Bool
    var curve: String
    var changed: Double
}

/// One month of one Mac's listening: rows of [minute, device index, dB, seconds, energy].
struct SyncMinutes: Codable {
    var devices: [String]
    var rows: [[Double]]
}

/// Everything but the listening, as one Mac knows it.
struct SyncPeer: Identifiable, Equatable {
    let id: String
    let name: String
    /// When it last wrote what it has.
    let seen: Date
}

struct SyncState: Codable {
    var version = 1
    var machine: String
    var name: String
    /// When this Mac started syncing: on a tie, the Mac that was there first wins.
    var since: Double
    var settings: [String: SyncValue]
    var devices: [SyncDevice]
    var history: [SyncEntry]
    var deletions: [String: Double]
    /// What the Mac that started syncing picked: the others follow it rather than asking again.
    var start: SyncStart? = nil
}

/// Picked on one Mac when syncing starts: whose settings (a machine), and whose earlier listening
/// (`AppModel.earlierListening`, "" = every Mac's).
struct SyncStart: Codable, Equatable {
    var settingsFrom: String
    var earlier: String
}

/// Keeps Decibel alike on the user's Macs through a "Decibel" folder in iCloud Drive. Each Mac writes only
/// its own folder (so nothing is ever written by two at once) and reads the others': their listening counts
/// with its own, and settings, device setups and measurements go to whichever changed last.
@MainActor
final class SyncEngine {
    nonisolated static var iCloudDrive: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }
    nonisolated static var isAvailable: Bool { FileManager.default.fileExists(atPath: iCloudDrive.path) }
    nonisolated static var defaultFolder: URL { iCloudDrive.appendingPathComponent("Decibel", isDirectory: true) }
    /// Without iCloud Drive (pairing with a code only): this Mac's files stay here and go out over the network.
    nonisolated static var localFolder: URL { supportFolder.appendingPathComponent("Sync", isDirectory: true) }
    /// What paired Macs sent, a folder each.
    nonisolated static var inboxFolder: URL { supportFolder.appendingPathComponent("Paired Macs", isDirectory: true) }
    /// Macs disconnected from: what they'd sent stays, read like the others' but never changing again.
    nonisolated static var disconnectedFolder: URL { supportFolder.appendingPathComponent("Disconnected Macs", isDirectory: true) }
    nonisolated private static var supportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Decibel", isDirectory: true)
    }

    /// This Mac's own id and when it started syncing: kept per Mac, never synced.
    static func machineID(_ defaults: UserDefaults = .standard) -> String {
        if let id = defaults.string(forKey: "syncMachineID") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "syncMachineID")
        return id
    }

    let store: DecibelStore
    let defaults: UserDefaults
    let folder: URL
    /// Other places other Macs' files arrive (from Macs paired with a code).
    let extraFolders: [URL]
    /// After each round: this Mac's files are up to date.
    var onSynced: (() -> Void)?
    /// Just turned on, the user not having picked which Mac to start from: only finds the others (their
    /// names), takes nothing and shows nothing of this Mac yet.
    var waiting = false
    /// This Mac's own files.
    var ownFolder: URL { own }
    let machine: String
    let since: Double
    let name: String
    /// Settings taken from another Mac (their keys), after they're in UserDefaults: read them again.
    var onSettings: (([String]) -> Void)?
    /// Listening, devices or measurements came in from another Mac.
    var onData: (() -> Void)?
    /// The other Macs syncing here, whenever they're looked at.
    var onPeers: (([SyncPeer]) -> Void)?
    /// While waiting: a Mac (paired, or on iCloud) that already syncs, and what it started from.
    var onPeerStarted: ((String, SyncStart?) -> Void)?
    /// What syncing here started from, told to the others in this Mac's state.
    var startedFrom: SyncStart? {
        get { defaults.data(forKey: Self.startKey).flatMap { try? JSONDecoder().decode(SyncStart.self, from: $0) } }
        set {
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.startKey)
            writtenRevision = -1
        }
    }
    static let startKey = "syncStart"
    private var peerNames: [String: String] = [:]

    private var timer: Timer?
    private var seen: [String: Date] = [:]
    private var writtenRevision = -1
    private var monthSignatures: [String: String] = [:]

    init(store: DecibelStore, defaults: UserDefaults = .standard, folder: URL = SyncEngine.defaultFolder,
         extraFolders: [URL] = [], name: String = Host.current().localizedName ?? "Mac") {
        self.store = store
        self.defaults = defaults
        self.folder = folder
        self.extraFolders = extraFolders
        self.name = name
        machine = Self.machineID(defaults)
        if defaults.object(forKey: "syncSince") == nil { defaults.set(Date().timeIntervalSince1970, forKey: "syncSince") }
        since = defaults.double(forKey: "syncSince")
    }

    func start() {
        sync()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Read the other Macs, then write this one if anything changed.
    func sync() {
        do {
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            if waiting {
                // Only this Mac's name, so the others (also waiting, perhaps) find it. Not its state from an
                // earlier time syncing: the others would take it as started, and follow it without asking.
                if FileManager.default.fileExists(atPath: own.appendingPathComponent("state.json").path) {
                    try? FileManager.default.removeItem(at: own.appendingPathComponent("state.json"))
                    writtenRevision = -1
                }
                try writeHello()
                try writeAlive()
                try readOthers()
                onSynced?()
                return
            }
            try? FileManager.default.removeItem(at: own.appendingPathComponent(Self.helloFile))
            try readOthers()
            try writeOwn()
            try writeAlive()
        } catch {
            log.error("Sync failed: \(error.localizedDescription, privacy: .public)")
        }
        onSynced?()
    }

    private var own: URL { folder.appendingPathComponent(machine, isDirectory: true) }

    // MARK: Choosing a Mac

    /// Every Mac takes this one's settings, devices and calibration (from then on, the newest change wins).
    func useThisMac() {
        // What's set here now, recorded first (just after turning on, nothing is yet), then made newest.
        var values: [String: String] = [:]
        for key in syncedKeys() { values[key] = currentValue(key) }
        try? store.recordLocalSettings(values)
        try? store.claimAll()
        writtenRevision = -1
        sync()
    }

    /// This Mac takes another's settings, devices and calibration, whenever they were changed.
    func adopt(from other: String) {
        defaults.set(other, forKey: Self.adoptKey)
        seen = seen.filter { !$0.key.contains("/\(other)/") }   // read its state again
        sync()
    }

    private static let adoptKey = "syncAdoptFrom"

    // MARK: Which settings travel

    /// Everything kept with the history, but not what belongs to this Mac's own hardware (the headphone jack,
    /// its speakers' EQ).
    func syncedKeys() -> [String] {
        let fixed = DecibelStore.keptSettings.filter { !Self.ownSettings.contains($0) }
        let eq = defaults.dictionaryRepresentation().keys.filter(Self.isSyncedEQ)
        return fixed + eq.sorted()
    }

    static func isSyncedEQ(_ key: String) -> Bool {
        key.hasPrefix(SoftwareEQ.keyPrefix) && !key.contains("BuiltIn") && !key.contains("#")
    }

    private func isSynced(_ key: String) -> Bool {
        (DecibelStore.keptSettings.contains(key) && !Self.ownSettings.contains(key)) || Self.isSyncedEQ(key)
    }

    /// Kept, but this Mac's own: its headphone jack, and which Macs it hides from its list.
    static let ownSettings: Set<String> = ["jackOutputs", "jackCurrent", "syncHiddenMacs"]

    private func currentValue(_ key: String) -> String {
        defaults.object(forKey: key)
            .flatMap { try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0) }?
            .base64EncodedString() ?? ""
    }

    // MARK: Writing

    private func writeOwn() throws {
        var values: [String: String] = [:]
        for key in syncedKeys() { values[key] = currentValue(key) }
        let settingsChanged = try store.recordLocalSettings(values)
        if settingsChanged || store.revision != writtenRevision {
            let state = SyncState(machine: machine, name: name, since: since, settings: try store.syncSettings(),
                                  devices: try store.syncDevices(), history: try store.syncHistory(),
                                  deletions: try store.deletions(), start: startedFrom)
            try write(JSONEncoder.stable.encode(state), to: "state.json")
            writtenRevision = store.revision
        }
        for month in try store.ownMonths() {
            let signature = try store.ownMonthSignature(month)
            guard monthSignatures[month] != signature else { continue }
            try write(JSONEncoder.stable.encode(store.ownMinutes(month)), to: "minutes-\(month).json")
            monthSignatures[month] = signature
        }
    }

    /// Just who this Mac is, while it waits: no settings, no listening.
    struct Hello: Codable { var machine: String; var name: String }
    static let helloFile = "hello.json"
    private var helloWritten = false

    private func writeHello() throws {
        guard !helloWritten || !FileManager.default.fileExists(atPath: own.appendingPathComponent(Self.helloFile).path) else { return }
        try write(JSONEncoder.stable.encode(Hello(machine: machine, name: name)), to: Self.helloFile)
        helloWritten = true
    }

    /// Every minute or so, so the others can tell this Mac is on (Connected) and not just quiet.
    static let aliveFile = "alive.json"
    private var aliveWritten = Date.distantPast

    private func writeAlive() throws {
        guard Date().timeIntervalSince(aliveWritten) >= 55 else { return }
        try write(Data("{\"at\":\(Int(Date().timeIntervalSince1970))}".utf8), to: Self.aliveFile)
        aliveWritten = Date()
    }

    private func write(_ data: Data, to name: String) throws {
        try data.write(to: own.appendingPathComponent(name), options: .atomic)
    }

    // MARK: Reading

    private func readOthers() throws {
        let fm = FileManager.default
        let listed = ([folder] + extraFolders).map {
            try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isDirectoryKey])
        }
        let macs = listed.flatMap { $0 ?? [] }
        var changedKeys: [String] = []
        var dataChanged = false
        for mac in macs where mac.lastPathComponent != machine && mac.hasDirectoryPath {
            let files = (try? fm.contentsOfDirectory(at: mac, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files {
                let name = file.lastPathComponent
                // Not downloaded yet (iCloud keeps a placeholder): fetch it, read it next time.
                if name.hasPrefix("."), name.hasSuffix(".icloud") {
                    let real = mac.appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
                    try? fm.startDownloadingUbiquitousItem(at: real)
                    continue
                }
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                guard let modified, seen[file.path] != modified, let data = try? Data(contentsOf: file) else { continue }
                if name == Self.aliveFile {
                    seen[file.path] = modified
                    continue
                }
                if name == Self.helloFile {
                    if let hello = try? JSONDecoder().decode(Hello.self, from: data), peerNames[hello.machine] == nil {
                        peerNames[hello.machine] = hello.name
                    }
                    seen[file.path] = modified
                    continue
                }
                if waiting {
                    // Only who's there; everything is read for real once syncing starts.
                    if name == "state.json", let state = try? JSONDecoder().decode(SyncState.self, from: data) {
                        peerNames[state.machine] = state.name
                        // Not a Mac disconnected from: its old files say nothing about now.
                        if !mac.path.hasPrefix(Self.disconnectedFolder.path) { onPeerStarted?(state.machine, state.start) }
                    }
                    continue
                }
                if name == "state.json", let state = try? JSONDecoder().decode(SyncState.self, from: data) {
                    let (keys, changed) = try take(state)
                    changedKeys += keys
                    dataChanged = dataChanged || changed
                } else if name.hasPrefix("minutes-"), name.hasSuffix(".json"),
                          let minutes = try? JSONDecoder().decode(SyncMinutes.self, from: data) {
                    let month = String(name.dropFirst("minutes-".count).dropLast(".json".count))
                    try store.replaceRemoteMinutes(machine: mac.lastPathComponent, month: month, minutes)
                    dataChanged = true
                } else if name.hasSuffix(".json") {
                    continue   // unreadable for now (half written): try again next time
                }
                seen[file.path] = modified
            }
        }
        if !changedKeys.isEmpty {
            onSettings?(changedKeys)
            // The app may write them back in its own way: that's the value now, not a change made here.
            let taken = try store.syncSettings()
            for key in changedKeys {
                try store.setSyncSetting(key, SyncValue(value: currentValue(key), changed: taken[key]?.changed ?? 0))
            }
        }
        // A Mac whose folder is gone turned syncing off (or was forgotten): its listening goes too. Only when
        // every folder could be listed, so a moment without iCloud Drive doesn't count.
        if !waiting, !listed.contains(where: { $0 == nil }) {
            let present = Set(macs.filter(\.hasDirectoryPath).map(\.lastPathComponent))
            for id in try store.remoteMachines() where !present.contains(id) {
                try store.forgetRemoteMinutes(machine: id)
                seen = seen.filter { !$0.key.contains("/\(id)/") }
                peerNames[id] = nil
                dataChanged = true
            }
        }
        if dataChanged { onData?() }
        // One entry per Mac, also when it comes both through iCloud and paired with a code.
        var peers: [String: SyncPeer] = [:]
        for mac in macs where mac.lastPathComponent != machine && mac.hasDirectoryPath {
            let id = mac.lastPathComponent
            // When it was last heard from: its newest file.
            let date = ["state.json", Self.helloFile, Self.aliveFile]
                .compactMap { try? mac.appendingPathComponent($0).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                .max()
            guard let name = peerNames[id], let date,
                  date > peers[id]?.seen ?? .distantPast else { continue }
            peers[id] = SyncPeer(id: id, name: name, seen: date)
        }
        onPeers?(peers.values.sorted { $0.name < $1.name })
    }

    /// Takes what's newer from another Mac's state. Returns the settings taken and whether anything else was.
    private func take(_ state: SyncState) throws -> ([String], Bool) {
        peerNames[state.machine] = state.name
        let adopting = defaults.string(forKey: Self.adoptKey) == state.machine
        if adopting { defaults.removeObject(forKey: Self.adoptKey) }
        let theirsFirst = state.since < since
        var keys: [String] = []
        var changed = false
        let local = try store.syncSettings()
        for (key, theirs) in state.settings where isSynced(key) {
            let mine = local[key]
            let take: Bool
            if adopting {
                take = theirs.value != currentValue(key)
            } else if let mine {
                take = theirs.value != mine.value
                    && (theirs.changed > mine.changed || (theirs.changed == mine.changed && theirsFirst))
            } else {
                take = theirs.value != currentValue(key)
            }
            guard take else { continue }
            if theirs.value.isEmpty {
                defaults.removeObject(forKey: key)
            } else if let data = Data(base64Encoded: theirs.value),
                      let value = try? PropertyListSerialization.propertyList(from: data, format: nil) {
                defaults.set(value, forKey: key)
            } else { continue }
            try store.setSyncSetting(key, theirs)
            keys.append(key)
        }
        for (key, at) in state.deletions where try store.apply(deletion: key, at: at) { changed = true }
        for device in state.devices where try store.apply(device, theirsFirst: theirsFirst, force: adopting) { changed = true }
        for entry in state.history where try store.apply(entry) { changed = true }
        return (keys, changed)
    }
}
