import CryptoKit
import Foundation
import Network
import os

private let linkLog = Logger(subsystem: "Decibel", category: "LocalLink")

/// A Mac paired with a code, and the key only the two of them know.
struct LinkedMac: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var key: String   // 32 bytes, base64
    /// Disconnected for now (either Mac switched it off): still listed, nothing goes either way.
    var paused: Bool? = nil
    /// When it was last switched off or on, on either Mac: the later switch wins.
    var switched: Double? = nil

    var isPaused: Bool { paused == true }
}

/// Syncing with Macs on other Apple Accounts, over the local network or, when they're apart, through Decibel's relay. One Mac shows a six-digit code, the other
/// types it: the two agree on a key (Curve25519), and the code proves to each that it's talking to the right
/// Mac. From then on each sends the other its sync files (the same ones iCloud Drive carries), encrypted
/// with that key; they land in a folder the sync engine reads like iCloud's.
@MainActor
final class LocalLink {
    static let service = "_decibel-sync._tcp"
    static let linkedKey = "syncLinkedMacs"
    /// Decibel's relay (relay/worker.js), for Macs on different networks. Set once it's deployed.
    nonisolated static let relayURL: URL? = URL(string: "https://decibel-relay.decibel-relay.workers.dev")

    nonisolated static func defaultRelay() -> RelayBoxes? {
        let url = UserDefaults.standard.string(forKey: "syncRelayURL").flatMap(URL.init(string:)) ?? relayURL
        return url.map { HTTPRelay(base: $0) }
    }

    let machine: String
    let name: String
    /// This Mac's own sync files, as the engine writes them.
    let outbox: URL
    /// The paired Macs' files, a folder each.
    let inbox: URL
    let defaults: UserDefaults
    let advertise: Bool
    let relay: RelayBoxes?
    /// Where a disconnected Mac's files are kept.
    let frozenFolder: URL

    /// New files from a paired Mac are in the inbox.
    var onReceived: (() -> Void)?
    /// Someone typed this Mac's code (or this Mac typed theirs): paired.
    var onLinked: ((LinkedMac) -> Void)?
    /// The code on screen stopped working (too many wrong tries).
    var onCodeGone: (() -> Void)?
    /// A paired Mac was disconnected (here, or it disconnected from this one).
    var onDisconnected: ((String) -> Void)?
    /// Listening, settings or devices going to or coming from a paired Mac (not just its "still here").
    var onActivity: ((String, Bool) -> Void)?

    private static func isNews(_ name: String) -> Bool {
        name != SyncEngine.aliveFile && name != byeFile && name != pauseFile && name != resumeFile
    }

    private(set) var linked: [LinkedMac]
    /// The code on screen, while one is.
    private(set) var code: String?
    private var codeExpires = Date.distantPast
    private var codeKey = Curve25519.KeyAgreement.PrivateKey()

    private var listener: NWListener?
    private var browser: NWBrowser?
    /// Decibel on other Macs here, by machine ID.
    private(set) var nearby: [String: NWEndpoint] = [:]
    /// What each paired Mac already has: file name → modification date.
    private var sent: [String: [String: Date]] = [:]
    private var sending: Set<String> = []
    private(set) var port: UInt16?

    init(machine: String, name: String, outbox: URL, inbox: URL, defaults: UserDefaults = .standard, advertise: Bool = true,
         relay: RelayBoxes? = LocalLink.defaultRelay(), frozenFolder: URL = SyncEngine.disconnectedFolder) {
        self.machine = machine
        self.name = name
        self.outbox = outbox
        self.inbox = inbox
        self.defaults = defaults
        self.advertise = advertise
        self.relay = relay
        self.frozenFolder = frozenFolder
        linked = (defaults.data(forKey: Self.linkedKey)).flatMap { try? JSONDecoder().decode([LinkedMac].self, from: $0) } ?? []
    }

    static func savedLinks(_ defaults: UserDefaults = .standard) -> [LinkedMac] {
        defaults.data(forKey: linkedKey).flatMap { try? JSONDecoder().decode([LinkedMac].self, from: $0) } ?? []
    }

    // MARK: Running

    func start() {
        guard listener == nil else { return }
        if relay != nil {
            // Often enough that a change shows up on the other Mac in seconds; unchanged boxes answer 304.
            relayTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pull() }
            }
            pull()
        }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        do {
            let listener = try NWListener(using: parameters)
            if advertise { listener.service = NWListener.Service(name: machine, type: Self.service) }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    if case .ready = state { self?.port = self?.listener?.port?.rawValue }
                    if case .failed(let error) = state { linkLog.error("Listener failed: \(error.localizedDescription, privacy: .public)") }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            linkLog.error("No listener: \(error.localizedDescription, privacy: .public)")
        }
        guard advertise else { return }
        let browser = NWBrowser(for: .bonjour(type: Self.service, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                var found: [String: NWEndpoint] = [:]
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint, name != self.machine { found[name] = result.endpoint }
                }
                let arrived = Set(found.keys).subtracting(self.nearby.keys)
                self.nearby = found
                // Back on the network: it may have missed things.
                for id in arrived { self.sent[id] = nil }
                if !arrived.isEmpty { self.push() }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        listener?.cancel()
        browser?.cancel()
        listener = nil
        browser = nil
        nearby = [:]
        relayTimer?.invalidate()
        relayTimer = nil
        hideCode()
    }

    // MARK: Pairing

    /// Wrong guesses at the code on screen; five and it stops working (show a new one).
    private var wrongTries = 0

    /// Six digits, good for three minutes.
    /// How long a code shown works before a new one takes its place.
    static let codeLife: TimeInterval = 60

    func showCode() -> String {
        let digits = (0..<6).map { _ in String(Int.random(in: 0...9)) }.joined()
        code = digits
        wrongTries = 0
        codeExpires = Date().addingTimeInterval(Self.codeLife + 5)   // a moment's grace for a code typed at the end
        codeKey = Curve25519.KeyAgreement.PrivateKey()
        hostOnRelay(digits)
        return digits
    }

    func hideCode() {
        code = nil
        hostTask?.cancel()
        hostTask = nil
    }

    enum PairError: Error { case notFound, wrongCode }

    /// Tries the code on each Decibel nearby that isn't paired yet, until one takes it.
    func pair(code: String, candidates: [NWEndpoint]? = nil, done: @escaping (Result<LinkedMac, PairError>) -> Void) {
        let linkedIDs = Set(linked.map(\.id))
        var queue = candidates ?? nearby.filter { !linkedIDs.contains($0.key) }.map(\.value)
        var refused = false
        func next() {
            guard !queue.isEmpty else {
                // Not here: perhaps the other Mac is somewhere else.
                Task { [weak self] in
                    let far = await self?.pairOnRelay(code: code)
                    done(far ?? .failure(refused ? .wrongCode : .notFound))
                }
                return
            }
            let endpoint = queue.removeFirst()
            tryPair(code: code, at: endpoint) { result in
                switch result {
                case .some(.success(let mac)): done(.success(mac))
                case .some(.failure): refused = true; next()
                case .none: next()
                }
            }
        }
        next()
    }

    /// nil: couldn't reach it, or it isn't showing a code.
    private func tryPair(code: String, at endpoint: NWEndpoint, _ done: @escaping (Result<LinkedMac, PairError>?) -> Void) {
        let connection = NWConnection(to: endpoint, using: .tcp)
        let mine = Curve25519.KeyAgreement.PrivateKey()
        var finished = false
        func finish(_ r: Result<LinkedMac, PairError>?) {
            guard !finished else { return }
            finished = true
            connection.cancel()
            done(r)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { finish(nil) }
        connection.start(queue: .main)
        send(Message(kind: "pair", machine: machine, name: name, publicKey: mine.publicKey.rawRepresentation.base64EncodedString()),
             on: connection)
        receive(on: connection) { [weak self] reply in
            guard let self, let reply, reply.kind == "key", let theirs = reply.publicKey.flatMap({ Data(base64Encoded: $0) }),
                  let key = Self.agree(mine, theirs, self.machine, reply.machine) else { finish(nil); return }
            self.send(Message(kind: "proof", machine: self.machine, name: self.name,
                              proof: Self.proof(key, "join", code)), on: connection)
            self.receive(on: connection) { answer in
                guard let answer else { finish(nil); return }
                guard answer.kind == "paired", answer.proof == Self.proof(key, "host", code) else { finish(.failure(.wrongCode)); return }
                let mac = LinkedMac(id: reply.machine, name: answer.name ?? reply.name ?? "Mac",
                                    key: key.withUnsafeBytes { Data($0) }.base64EncodedString())
                self.link(mac)
                finish(.success(mac))
            }
        }
    }

    /// The key both Macs end up with, tied to the two of them.
    private static func agree(_ mine: Curve25519.KeyAgreement.PrivateKey, _ theirs: Data, _ a: String, _ b: String) -> SymmetricKey? {
        guard let public_ = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
              let secret = try? mine.sharedSecretFromKeyAgreement(with: public_) else { return nil }
        let ids = [a, b].sorted().joined(separator: "|")
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("Decibel sync".utf8),
                                              sharedInfo: Data(ids.utf8), outputByteCount: 32)
    }

    private static func proof(_ key: SymmetricKey, _ role: String, _ code: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data("\(role)|\(code)".utf8), using: key)).base64EncodedString()
    }

    private func link(_ mac: LinkedMac) {
        // Paired again after a disconnect: fresh files come, the frozen ones go.
        try? FileManager.default.removeItem(at: frozenFolder.appendingPathComponent(mac.id, isDirectory: true))
        linked.removeAll { $0.id == mac.id }
        linked.append(mac)
        save()
        hideCode()
        sent[mac.id] = nil
        relaySent[mac.id] = nil
        onLinked?(mac)
        push()
        // It sends its files about now too: look often for a minute.
        for delay in stride(from: 3.0, through: 60, by: 3) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.pull() }
        }
    }

    /// Stops syncing with a paired Mac: each keeps what it has so far. `tell`: let it know, so it stops too.
    func disconnect(_ id: String, tell: Bool = true) {
        guard let mac = linked.first(where: { $0.id == id }) else { return }
        if tell, let key = mac.symmetricKey {
            let bye = [Self.byeFile: Data("{}".utf8).base64EncodedString()]
            if let endpoint = nearby[id], let plain = try? JSONEncoder().encode(bye),
               let box = try? ChaChaPoly.seal(plain, using: key).combined {
                let connection = NWConnection(to: endpoint, using: .tcp)
                connection.start(queue: .main)
                send(Message(kind: "files", machine: machine, box: box.base64EncodedString()), on: connection) { _ in connection.cancel() }
            }
            if let relay, let list = try? JSONEncoder().encode([Self.byeFile: Date().timeIntervalSince1970]),
               let box = Self.seal(list, key) {
                let index = Self.fileBox(key, machine, "index")
                Task { try? await relay.put(index, box, ttl: Self.fileLife) }
            }
        }
        linked.removeAll { $0.id == id }
        save()
        relaySent[id] = nil
        relayGot[id] = nil
        relayIndexTag[id] = nil
        // What it sent stays where the sync engine still reads it, frozen.
        let fm = FileManager.default
        let frozen = frozenFolder.appendingPathComponent(id, isDirectory: true)
        try? fm.createDirectory(at: frozenFolder, withIntermediateDirectories: true)
        try? fm.removeItem(at: frozen)
        try? fm.moveItem(at: inbox.appendingPathComponent(id, isDirectory: true), to: frozen)
        onDisconnected?(id)
    }

    static let byeFile = "bye.json"
    static let pauseFile = "pause.json"
    static let resumeFile = "resume.json"

    /// Disconnects (off) or connects again (on) a paired Mac, keeping it listed; the other Mac follows.
    func setConnected(_ id: String, _ on: Bool) {
        guard let i = linked.firstIndex(where: { $0.id == id }), linked[i].isPaused == on else { return }
        let at = Date().timeIntervalSince1970
        apply(i, on: on, at: at)
        guard let key = linked[i].symmetricKey else { return }
        if !on {
            // Off: a list with only that, where its files were listed; nothing more goes until it's on again.
            if let endpoint = nearby[id], let plain = try? JSONEncoder().encode([Self.pauseFile: Data(String(at).utf8).base64EncodedString()]),
               let box = try? ChaChaPoly.seal(plain, using: key).combined {
                let connection = NWConnection(to: endpoint, using: .tcp)
                connection.start(queue: .main)
                send(Message(kind: "files", machine: machine, box: box.base64EncodedString()), on: connection) { _ in connection.cancel() }
            }
            if let relay, let list = try? JSONEncoder().encode([Self.pauseFile: at]), let box = Self.seal(list, key) {
                let index = Self.fileBox(key, machine, "index")
                Task { try? await relay.put(index, box, ttl: Self.fileLife) }
            }
        } else {
            if let endpoint = nearby[id], let plain = try? JSONEncoder().encode([Self.resumeFile: Data(String(at).utf8).base64EncodedString()]),
               let box = try? ChaChaPoly.seal(plain, using: key).combined {
                let connection = NWConnection(to: endpoint, using: .tcp)
                connection.start(queue: .main)
                send(Message(kind: "files", machine: machine, box: box.base64EncodedString()), on: connection) { _ in connection.cancel() }
            }
            push()
            pull()
        }
    }

    /// The other Mac switched it: follows, unless this one switched it later.
    private func switched(_ id: String, on: Bool, at: Double) {
        guard let i = linked.firstIndex(where: { $0.id == id }), at > (linked[i].switched ?? 0) else { return }
        guard linked[i].isPaused == on else { linked[i].switched = at; save(); return }
        apply(i, on: on, at: at)
        if on { push() }
    }

    private func apply(_ i: Int, on: Bool, at: Double) {
        let id = linked[i].id
        linked[i].paused = on ? nil : true
        linked[i].switched = at
        save()
        // On again: everything goes over once more, so both are up to date.
        sent[id] = nil
        relaySent[id] = nil
        relayGot[id] = nil
        onDisconnected?(id)
    }

    func forget(_ id: String) {
        if let mac = linked.first(where: { $0.id == id }), let relay, let key = mac.symmetricKey {
            let box = Self.fileBox(key, machine, "index")
            Task { try? await relay.delete(box) }
        }
        relaySent[id] = nil
        relayGot[id] = nil
        relayIndexTag[id] = nil
        linked.removeAll { $0.id == id }
        save()
        try? FileManager.default.removeItem(at: inbox.appendingPathComponent(id, isDirectory: true))
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(linked), forKey: Self.linkedKey)
    }

    // MARK: Files

    /// Sends each paired Mac nearby what changed in this Mac's files since it last got them.
    func push(overriding endpoints: [String: NWEndpoint]? = nil) {
        let files = (try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        pushToRelay(files)
        for mac in linked where !sending.contains(mac.id) && !mac.isPaused {
            guard let endpoint = endpoints?[mac.id] ?? nearby[mac.id],
                  let keyData = Data(base64Encoded: mac.key) else { continue }
            var batch: [String: String] = [:]
            var dates: [String: Date] = [:]
            for file in files where file.pathExtension == "json" {
                let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                guard sent[mac.id]?[file.lastPathComponent] != date, let data = try? Data(contentsOf: file) else { continue }
                batch[file.lastPathComponent] = data.base64EncodedString()
                dates[file.lastPathComponent] = date
            }
            guard !batch.isEmpty, let plain = try? JSONEncoder().encode(batch),
                  let box = try? ChaChaPoly.seal(plain, using: SymmetricKey(data: keyData)).combined else { continue }
            sending.insert(mac.id)
            let connection = NWConnection(to: endpoint, using: .tcp)
            connection.start(queue: .main)
            send(Message(kind: "files", machine: machine, box: box.base64EncodedString()), on: connection) { [weak self] ok in
                guard let self else { return }
                self.sending.remove(mac.id)
                if ok { self.sent[mac.id, default: [:]].merge(dates) { $1 } }
                connection.cancel()
            }
        }
    }

    // MARK: Incoming

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .main)
        receive(on: connection) { [weak self] message in
            guard let self, let message else { connection.cancel(); return }
            switch message.kind {
            case "pair": self.hostPairing(message, on: connection)
            case "files": self.take(message); connection.cancel()
            default: connection.cancel()
            }
        }
    }

    /// Someone is typing a code: only while this Mac shows one, and only if theirs is it.
    private func hostPairing(_ hello: Message, on connection: NWConnection) {
        guard let code, Date() < codeExpires, let theirs = hello.publicKey.flatMap({ Data(base64Encoded: $0) }),
              let key = Self.agree(codeKey, theirs, machine, hello.machine) else {
            send(Message(kind: "refused", machine: machine), on: connection) { _ in connection.cancel() }
            return
        }
        send(Message(kind: "key", machine: machine, name: name,
                     publicKey: codeKey.publicKey.rawRepresentation.base64EncodedString()), on: connection)
        receive(on: connection) { [weak self] message in
            guard let self, let message, message.kind == "proof" else { connection.cancel(); return }
            guard message.proof == Self.proof(key, "join", code) else {
                self.wrongTries += 1
                if self.wrongTries >= 5 { self.codeGone() }
                self.send(Message(kind: "refused", machine: self.machine), on: connection) { _ in connection.cancel() }
                return
            }
            self.send(Message(kind: "paired", machine: self.machine, name: self.name,
                              proof: Self.proof(key, "host", code)), on: connection) { _ in connection.cancel() }
            self.link(LinkedMac(id: hello.machine, name: message.name ?? hello.name ?? "Mac",
                                key: key.withUnsafeBytes { Data($0) }.base64EncodedString()))
        }
    }

    private func take(_ message: Message) {
        guard let mac = linked.first(where: { $0.id == message.machine }), let keyData = Data(base64Encoded: mac.key),
              let boxData = message.box.flatMap({ Data(base64Encoded: $0) }),
              let box = try? ChaChaPoly.SealedBox(combined: boxData),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: keyData)),
              let files = try? JSONDecoder().decode([String: String].self, from: plain) else { return }
        let folder = inbox.appendingPathComponent(mac.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if files[Self.byeFile] != nil {
            disconnect(mac.id, tell: false)
            return
        }
        for (control, on) in [(Self.pauseFile, false), (Self.resumeFile, true)] {
            if let at = files[control].flatMap({ Data(base64Encoded: $0) }).flatMap({ Double(String(decoding: $0, as: UTF8.self)) }) {
                switched(mac.id, on: on, at: at)
            }
        }
        guard linked.first(where: { $0.id == mac.id })?.isPaused == false else { return }
        if files.keys.contains(where: Self.isNews) {
            onActivity?(mac.id, true)
            onActivity?(mac.id, false)
        }
        for (name, base64) in files {
            // Only plain file names: nothing outside its folder.
            guard !name.contains("/"), !name.hasPrefix("."), name.hasSuffix(".json"),
                  name != Self.pauseFile, name != Self.resumeFile,
                  let data = Data(base64Encoded: base64) else { continue }
            try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
        }
        onReceived?()
    }

    // MARK: Relay

    private var relayTimer: Timer?
    private var hostTask: Task<Void, Never>?
    /// What's on the relay for each paired Mac: file name → modification date.
    private var relaySent: [String: [String: Date]] = [:]
    /// What's been fetched from it, from each paired Mac.
    private var relayGot: [String: [String: Double]] = [:]
    private var relayIndexTag: [String: String] = [:]
    private var relayPushing = false
    private var relayPushAgain = false
    private var pulling = false
    private static let fileLife = 90 * 24 * 3600

    /// While a code is on screen, it's on the relay too (under its hash, with this Mac's key): a Mac anywhere
    /// can type it.
    private func hostOnRelay(_ code: String) {
        hostTask?.cancel()
        hostTask = nil
        guard let relay, let offer = try? JSONEncoder().encode(
            Message(kind: "key", machine: machine, name: name, publicKey: codeKey.publicKey.rawRepresentation.base64EncodedString()))
        else { return }
        hostTask = Task { [weak self] in
            try? await relay.put(Self.pairBox(code, "host"), offer, ttl: 180)
            var tag: String?
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.code == code, Date() < self.codeExpires else { break }
                guard case .data(let data, let newTag)? = try? await relay.get(Self.pairBox(code, "join"), etag: tag) else { continue }
                tag = newTag
                guard let join = try? JSONDecoder().decode(Message.self, from: data) else { continue }
                if self.joinedOnRelay(join, code: code, relay: relay) { break }
            }
            try? await relay.delete(Self.pairBox(code, "host"))
        }
    }

    /// true: done with this code (paired, or too many wrong tries).
    private func joinedOnRelay(_ join: Message, code: String, relay: RelayBoxes) -> Bool {
        guard join.machine != machine, let theirs = join.publicKey.flatMap({ Data(base64Encoded: $0) }),
              let key = Self.agree(codeKey, theirs, machine, join.machine) else { return false }
        guard join.proof == Self.proof(key, "join", code) else {
            wrongTries += 1
            guard wrongTries >= 5 else { return false }
            codeGone()
            return true
        }
        if let answer = try? JSONEncoder().encode(Message(kind: "paired", machine: machine, name: name,
                                                           proof: Self.proof(key, "host", code))) {
            Task {
                try? await relay.put(Self.pairBox(code, "done"), answer, ttl: 180)
                try? await relay.delete(Self.pairBox(code, "join"))
            }
        }
        link(LinkedMac(id: join.machine, name: join.name ?? "Mac", key: key.withUnsafeBytes { Data($0) }.base64EncodedString()))
        return true
    }

    private func codeGone() {
        code = nil
        onCodeGone?()
    }

    /// Typing a code shown on a Mac elsewhere. nil: no Mac is showing it.
    private func pairOnRelay(code: String) async -> Result<LinkedMac, PairError>? {
        guard let relay, case .data(let data, _)? = try? await relay.get(Self.pairBox(code, "host"), etag: nil),
              let offer = try? JSONDecoder().decode(Message.self, from: data), offer.machine != machine,
              let theirs = offer.publicKey.flatMap({ Data(base64Encoded: $0) }) else { return nil }
        let mine = Curve25519.KeyAgreement.PrivateKey()
        guard let key = Self.agree(mine, theirs, machine, offer.machine),
              let join = try? JSONEncoder().encode(Message(kind: "proof", machine: machine, name: name,
                                                           publicKey: mine.publicKey.rawRepresentation.base64EncodedString(),
                                                           proof: Self.proof(key, "join", code))),
              (try? await relay.put(Self.pairBox(code, "join"), join, ttl: 180)) != nil else { return nil }
        for _ in 0..<12 {
            try? await Task.sleep(for: .seconds(1.5))
            guard case .data(let data, _)? = try? await relay.get(Self.pairBox(code, "done"), etag: nil),
                  let answer = try? JSONDecoder().decode(Message.self, from: data),
                  answer.machine == offer.machine, answer.proof == Self.proof(key, "host", code) else { continue }
            try? await relay.delete(Self.pairBox(code, "done"))
            let mac = LinkedMac(id: offer.machine, name: answer.name ?? offer.name ?? "Mac",
                                key: key.withUnsafeBytes { Data($0) }.base64EncodedString())
            link(mac)
            return .success(mac)
        }
        return .failure(.notFound)
    }

    /// Sends what changed to the relay, for each paired Mac, then a list of everything there.
    private func pushToRelay(_ files: [URL]) {
        guard let relay, !linked.isEmpty else { return }
        guard !relayPushing else { relayPushAgain = true; return }
        var jobs: [(mac: String, uploads: [(String, Data)], index: (String, Data), dates: [String: Date])] = []
        let json = files.filter { $0.pathExtension == "json" }
        for mac in linked where !mac.isPaused {
            guard let key = mac.symmetricKey else { continue }
            var uploads: [(String, Data)] = []
            var dates: [String: Date] = [:]
            var index: [String: Double] = [:]
            for file in json {
                let name = file.lastPathComponent
                let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                index[name] = date.timeIntervalSince1970
                guard relaySent[mac.id]?[name] != date else { continue }
                guard let data = try? Data(contentsOf: file), let box = Self.seal(data, key) else { continue }
                uploads.append((Self.fileBox(key, machine, "file|\(name)"), box))
                dates[name] = date
            }
            if let at = mac.switched { index[Self.resumeFile] = at }   // switched back on: the other Mac follows
            guard !uploads.isEmpty, let list = try? JSONEncoder().encode(index), let box = Self.seal(list, key) else { continue }
            jobs.append((mac.id, uploads, (Self.fileBox(key, machine, "index"), box), dates))
        }
        guard !jobs.isEmpty else { return }
        relayPushing = true
        Task { [weak self] in
            for job in jobs {
                let news = job.dates.keys.contains(where: Self.isNews)
                if news { self?.onActivity?(job.mac, true) }
                defer { if news { self?.onActivity?(job.mac, false) } }
                do {
                    for (id, box) in job.uploads { try await relay.put(id, box, ttl: Self.fileLife) }
                    try await relay.put(job.index.0, job.index.1, ttl: Self.fileLife)
                    self?.relaySent[job.mac, default: [:]].merge(job.dates) { $1 }
                } catch {
                    linkLog.error("Relay upload failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            guard let self else { return }
            self.relayPushing = false
            if self.relayPushAgain {
                self.relayPushAgain = false
                self.push()
            }
        }
    }

    /// Fetches from the relay what each paired Mac changed since last time.
    func pull(done: (() -> Void)? = nil) {
        guard let relay, !pulling, !linked.isEmpty else { done?(); return }
        pulling = true
        let macs = linked
        Task { [weak self] in
            var any = false
            for mac in macs {
                guard let self, let key = mac.symmetricKey,
                      case .data(let data, let tag)? = try? await relay.get(Self.fileBox(key, mac.id, "index"), etag: self.relayIndexTag[mac.id]),
                      let list = Self.open(data, key), let index = try? JSONDecoder().decode([String: Double].self, from: list)
                else { continue }
                if index[Self.byeFile] != nil {
                    if self.linked.contains(where: { $0.id == mac.id }) { self.disconnect(mac.id, tell: false); any = true }
                    continue
                }
                if let at = index[Self.pauseFile] { self.switched(mac.id, on: false, at: at) }
                if let at = index[Self.resumeFile] { self.switched(mac.id, on: true, at: at) }
                guard self.linked.first(where: { $0.id == mac.id })?.isPaused == false else {
                    self.relayIndexTag[mac.id] = tag
                    continue
                }
                let folder = self.inbox.appendingPathComponent(mac.id, isDirectory: true)
                var complete = true
                let news = index.contains { self.relayGot[mac.id]?[$0.key] != $0.value && Self.isNews($0.key) }
                if news { self.onActivity?(mac.id, true) }
                defer { if news { self.onActivity?(mac.id, false) } }
                for (name, date) in index where self.relayGot[mac.id]?[name] != date {
                    guard !name.contains("/"), !name.hasPrefix("."), name.hasSuffix(".json"),
                          name != Self.pauseFile, name != Self.resumeFile else { continue }
                    guard case .data(let box, _)? = try? await relay.get(Self.fileBox(key, mac.id, "file|\(name)"), etag: nil),
                          let plain = Self.open(box, key), self.linked.contains(where: { $0.id == mac.id }) else { complete = false; continue }
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    guard (try? plain.write(to: folder.appendingPathComponent(name), options: .atomic)) != nil else { complete = false; continue }
                    self.relayGot[mac.id, default: [:]][name] = date
                    any = true
                }
                if complete { self.relayIndexTag[mac.id] = tag }
            }
            self?.pulling = false
            if any { self?.onReceived?() }
            done?()
        }
    }

    private static func pairBox(_ code: String, _ role: String) -> String {
        SHA256.hash(data: Data("Decibel pair|\(code)|\(role)".utf8)).hex
    }

    /// A box only the two paired Macs can name: what `sender` keeps there.
    private static func fileBox(_ key: SymmetricKey, _ sender: String, _ what: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data("\(sender)|\(what)".utf8), using: key)).hex
    }

    private static func seal(_ data: Data, _ key: SymmetricKey) -> Data? {
        guard let packed = try? (data as NSData).compressed(using: .zlib) as Data else { return nil }
        return try? ChaChaPoly.seal(packed, using: key).combined
    }

    private static func open(_ data: Data, _ key: SymmetricKey) -> Data? {
        guard let box = try? ChaChaPoly.SealedBox(combined: data), let packed = try? ChaChaPoly.open(box, using: key) else { return nil }
        return try? (packed as NSData).decompressed(using: .zlib) as Data
    }

    // MARK: Wire

    struct Message: Codable {
        var kind: String
        var machine: String
        var name: String? = nil
        var publicKey: String? = nil
        var proof: String? = nil
        var box: String? = nil
    }

    /// Each message: its length (4 bytes) and its JSON.
    private func send(_ message: Message, on connection: NWConnection, done: ((Bool) -> Void)? = nil) {
        guard let body = try? JSONEncoder().encode(message) else { done?(false); return }
        var length = UInt32(body.count).bigEndian
        let frame = Data(bytes: &length, count: 4) + body
        connection.send(content: frame, completion: .contentProcessed { error in
            MainActor.assumeIsolated { done?(error == nil) }
        })
    }

    private func receive(on connection: NWConnection, _ handle: @escaping (Message?) -> Void) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, _ in
            MainActor.assumeIsolated {
                guard let header, header.count == 4 else { handle(nil); return }
                let length = header.reduce(0) { $0 << 8 | Int($1) }
                guard length > 0, length < 64_000_000 else { handle(nil); return }
                connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                    MainActor.assumeIsolated {
                        handle(body.flatMap { try? JSONDecoder().decode(Message.self, from: $0) })
                    }
                }
            }
        }
    }
}

extension LinkedMac {
    var symmetricKey: SymmetricKey? { Data(base64Encoded: key).map { SymmetricKey(data: $0) } }
}

extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
