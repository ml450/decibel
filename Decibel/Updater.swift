import AppKit
import Observation

/// Checks GitHub Releases (ml450/decibel) for a newer version and installs it in place.
@MainActor @Observable
final class Updater {
    enum State: Equatable {
        case idle, checking, upToDate
        case available(version: String)
        case installing
        case failed(String)
    }

    static let repo = "ml450/decibel"
    static let assetName = "Decibel.zip"

    private(set) var state: State = .idle
    @ObservationIgnored private var downloadURL: URL?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastCheck = Date.distantPast

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Also offer test versions (GitHub pre-releases such as 2.8-beta.1), not just the finished ones.
    /// Turns itself off once a finished version is installed, so the setting (and its row) go away with
    /// the betas; ⌥ Option in Settings shows it again for the next round.
    var betaUpdates = Updater.betaUpdatesAtLaunch() {
        didSet {
            UserDefaults.standard.set(betaUpdates, forKey: "betaUpdates")
            Task { await check(userInitiated: false) }
        }
    }

    private static func betaUpdatesAtLaunch() -> Bool {
        let defaults = UserDefaults.standard
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let previous = defaults.string(forKey: "lastLaunchedVersion")
        if previous != version { defaults.set(version, forKey: "lastLaunchedVersion") }
        // No record means the version before had no such record either: one of the betas that had the switch.
        if previous != version, previous?.contains("-beta") ?? true, !version.contains("-beta") {
            defaults.set(false, forKey: "betaUpdates")
        }
        return defaults.bool(forKey: "betaUpdates")
    }

    /// "2.8 beta 1" for "2.8-beta.1".
    nonisolated static func displayVersion(_ v: String) -> String {
        v.replacingOccurrences(of: "-beta.", with: " beta ").replacingOccurrences(of: "-beta", with: " beta")
    }

    var updateAvailable: Bool {
        if case .available = state { return true }
        return false
    }

    /// Quiet checks at launch, every hour, and when the panel opens (see `checkIfStale`).
    func startAutomaticChecks() {
        Task { await check(userInitiated: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.check(userInitiated: false) } }
        }
    }

    /// Called every time the panel opens, so a new version shows up right away (30 s guard against double opens).
    func checkIfStale() {
        guard Date().timeIntervalSince(lastCheck) > 30 else { return }
        Task { await check(userInitiated: false) }
    }

    func check(userInitiated: Bool = true) async {
        if state == .checking || state == .installing { return }
        let previous = state
        if userInitiated { state = .checking }
        lastCheck = Date()
        do {
            let latest = try await (betaUpdates ? Self.newestVersionIncludingBetas() : Self.latestVersion())
            if Self.isNewer(latest, than: currentVersion) {
                downloadURL = URL(string: "https://github.com/\(Self.repo)/releases/download/v\(latest)/\(Self.assetName)")
                state = .available(version: latest)
            } else {
                state = userInitiated ? .upToDate : (previous == .checking ? .idle : previous)
                if userInitiated { resetAfterDelay() }
            }
        } catch {
            log.error("Update check failed: \(error.localizedDescription, privacy: .public)")
            state = userInitiated ? .failed("Couldn't check for updates") : previous
            if userInitiated { resetAfterDelay() }
        }
    }

    /// Reads the newest tag from the redirect github.com/<repo>/releases/latest → …/releases/tag/vX.Y.Z.
    /// Unlike api.github.com this isn't limited to 60 requests an hour per network, so a whole office can check.
    static func latestVersion() async throws -> String {
        // A throwaway query skips GitHub's cache, which can point at the previous release for a few minutes.
        var request = URLRequest(url: URL(string: "https://github.com/\(repo)/releases/latest?t=\(Int(Date().timeIntervalSince1970))")!)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let final = http.url, final.pathComponents.contains("tag") else {
            throw UpdateError("No release found")
        }
        return final.lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
    }

    /// The newest release of any kind, betas included, from the releases feed (also not rate-limited).
    static func newestVersionIncludingBetas() async throws -> String {
        // A changing query skips GitHub's cache, which otherwise served the previous beta for minutes.
        var request = URLRequest(url: URL(string: "https://github.com/\(repo)/releases.atom?t=\(Int(Date().timeIntervalSince1970))")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let feed = String(data: data, encoding: .utf8),
              let newest = versions(inFeed: feed).max(by: { isNewer($1, than: $0) }) else {
            throw UpdateError("No release found")
        }
        return newest
    }

    /// Version numbers from the feed's links to …/releases/tag/vX.
    nonisolated static func versions(inFeed feed: String) -> [String] {
        feed.matches(of: #/releases/tag/v([0-9][0-9A-Za-z.\-]*)/#).map { String($0.output.1) }
    }

    /// Downloads the zip, verifies it is a validly signed Decibel, swaps it in and relaunches.
    func install(beforeQuit: @escaping () -> Void) async {
        guard let downloadURL else { return }
        state = .installing
        do {
            let (zip, _) = try await URLSession.shared.download(from: downloadURL)
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("DecibelUpdate-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try await run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])

            let newApp = work.appendingPathComponent("Decibel.app")
            guard let bundle = Bundle(url: newApp),
                  bundle.bundleIdentifier == Bundle.main.bundleIdentifier else {
                throw UpdateError("The download isn't a Decibel app")
            }
            try await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])

            // Replace the running bundle (macOS allows this), then relaunch once we have quit. When the app runs
            // from somewhere we can't write (opened straight from Downloads, so macOS runs a read-only
            // translocated copy, or from a disk image), install into Applications instead.
            let target = Self.installTarget(running: Bundle.main.bundleURL)
            let fm = FileManager.default
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let backup = work.appendingPathComponent("Decibel-old.app")
            let hadOld = fm.fileExists(atPath: target.path)
            if hadOld { try fm.moveItem(at: target, to: backup) }
            do {
                try fm.moveItem(at: newApp, to: target)
            } catch {
                if hadOld { try? fm.moveItem(at: backup, to: target) }
                throw error
            }
            log.info("Updated \(target.path, privacy: .public)")

            let pid = ProcessInfo.processInfo.processIdentifier
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunch.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"\(target.path)\""]
            try relaunch.run()
            beforeQuit()
            NSApp.terminate(nil)
        } catch {
            log.error("Update failed: \(error.localizedDescription, privacy: .public)")
            state = .failed(error.localizedDescription)
        }
    }

    func openReleasePage() {
        NSWorkspace.shared.open(URL(string: "https://github.com/\(Self.repo)/releases/latest")!)
    }

    // MARK: Helpers

    /// Where the update goes: over the running app when that folder is writable, otherwise /Applications
    /// (or ~/Applications if that isn't writable either).
    nonisolated static func installTarget(running app: URL,
                                          writable: (String) -> Bool = { FileManager.default.isWritableFile(atPath: $0) }) -> URL {
        let folder = app.deletingLastPathComponent().path
        let translocated = app.path.contains("/AppTranslocation/")
        let mounted = app.path.hasPrefix("/Volumes/")
        if !translocated, !mounted, writable(folder), writable(app.path) { return app }
        if writable("/Applications") { return URL(fileURLWithPath: "/Applications/Decibel.app") }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Decibel.app")
    }

    /// "2.8" > "2.8-beta.2" > "2.8-beta.1" > "2.7.1": a beta comes before the finished version it leads to.
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> (core: [Int], beta: Int?) {
            let halves = v.split(separator: "-", maxSplits: 1)
            let core = (halves.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            guard halves.count > 1 else { return (core, nil) }
            return (core, Int(halves[1].filter(\.isNumber)) ?? 0)
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.core.count, pb.core.count) {
            let x = i < pa.core.count ? pa.core[i] : 0, y = i < pb.core.count ? pb.core[i] : 0
            if x != y { return x > y }
        }
        switch (pa.beta, pb.beta) {
        case (nil, nil): return false
        case (nil, _): return true           // the finished version beats its betas
        case (_, nil): return false
        case let (x?, y?): return x > y
        }
    }

    private func resetAfterDelay() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            if self.state == .upToDate || { if case .failed = self.state { return true }; return false }() {
                self.state = .idle
            }
        }
    }

    private func run(_ tool: String, _ args: [String]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            p.terminationHandler = { proc in
                proc.terminationStatus == 0
                    ? cont.resume()
                    : cont.resume(throwing: UpdateError("\((tool as NSString).lastPathComponent) failed (\(proc.terminationStatus))"))
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }

    private struct UpdateError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
