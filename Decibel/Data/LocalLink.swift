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
}

/// Syncing with Macs on other Apple Accounts, over the local network. One Mac shows a six-digit code, the other
/// types it: the two agree on a key (Curve25519), and the code proves to each that it's talking to the right
/// Mac. From then on each sends the other its sync files (the same ones iCloud Drive carries), encrypted
/// with that key; they land in a folder the sync engine reads like iCloud's.
@MainActor
final class LocalLink {
    static let service = "_decibel-sync._tcp"
    static let linkedKey = "syncLinkedMacs"

    let machine: String
    let name: String
    /// This Mac's own sync files, as the engine writes them.
    let outbox: URL
    /// The paired Macs' files, a folder each.
    let inbox: URL
    let defaults: UserDefaults
    let advertise: Bool

    /// New files from a paired Mac are in the inbox.
    var onReceived: (() -> Void)?
    /// Someone typed this Mac's code (or this Mac typed theirs): paired.
    var onLinked: ((LinkedMac) -> Void)?
    /// The code on screen stopped working (too many wrong tries).
    var onCodeGone: (() -> Void)?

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

    init(machine: String, name: String, outbox: URL, inbox: URL, defaults: UserDefaults = .standard, advertise: Bool = true) {
        self.machine = machine
        self.name = name
        self.outbox = outbox
        self.inbox = inbox
        self.defaults = defaults
        self.advertise = advertise
        linked = (defaults.data(forKey: Self.linkedKey)).flatMap { try? JSONDecoder().decode([LinkedMac].self, from: $0) } ?? []
    }

    static func savedLinks(_ defaults: UserDefaults = .standard) -> [LinkedMac] {
        defaults.data(forKey: linkedKey).flatMap { try? JSONDecoder().decode([LinkedMac].self, from: $0) } ?? []
    }

    // MARK: Running

    func start() {
        guard listener == nil else { return }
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
        code = nil
    }

    // MARK: Pairing

    /// Wrong guesses at the code on screen; five and it stops working (show a new one).
    private var wrongTries = 0

    /// Six digits, good for three minutes.
    func showCode() -> String {
        let digits = (0..<6).map { _ in String(Int.random(in: 0...9)) }.joined()
        code = digits
        wrongTries = 0
        codeExpires = Date().addingTimeInterval(180)
        codeKey = Curve25519.KeyAgreement.PrivateKey()
        return digits
    }

    func hideCode() { code = nil }

    enum PairError: Error { case notFound, wrongCode }

    /// Tries the code on each Decibel nearby that isn't paired yet, until one takes it.
    func pair(code: String, candidates: [NWEndpoint]? = nil, done: @escaping (Result<LinkedMac, PairError>) -> Void) {
        let linkedIDs = Set(linked.map(\.id))
        var queue = candidates ?? nearby.filter { !linkedIDs.contains($0.key) }.map(\.value)
        var refused = false
        func next() {
            guard !queue.isEmpty else { done(.failure(refused ? .wrongCode : .notFound)); return }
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
        linked.removeAll { $0.id == mac.id }
        linked.append(mac)
        save()
        code = nil
        sent[mac.id] = nil
        onLinked?(mac)
        push()
    }

    func forget(_ id: String) {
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
        for mac in linked where !sending.contains(mac.id) {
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
                if self.wrongTries >= 5 { self.code = nil; self.onCodeGone?() }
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
        for (name, base64) in files {
            // Only plain file names: nothing outside its folder.
            guard !name.contains("/"), !name.hasPrefix("."), name.hasSuffix(".json"),
                  let data = Data(base64Encoded: base64) else { continue }
            try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
        }
        onReceived?()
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
