import AppKit
import IOKit.ps
import SwiftUI

/// Sync's own page. First the codes (this Mac's, and a box for the other's); once another Mac is there,
/// which Mac's settings and whose listening to start from; then the Macs it syncs with, live.
struct SyncPage: View {
    @Environment(AppModel.self) private var model
    /// Pairing one more Mac, when there already are some.
    @State private var addingMac = false
    /// Why the typed code didn't pair, under its box.
    @State private var codeProblem: String?
    @State private var searching = false
    /// Before starting: the Mac whose settings everyone gets ("" = this one), and whose listening (nil = all).
    @State private var settingsFrom: String?
    @State private var listeningFrom: String?
    /// Start Syncing pressed with no Mac picked: the tiles light up for a moment.
    @State private var nudge = false
    @State private var phase = Phase.idle
    @State private var rightClicks = RightClickWatcher()
    /// Picking here after all, though the other Mac was where the code was typed.
    @State private var chooseHere = false
    /// The Mac row swiped open, if any.
    @State private var openRow: String?
    @State private var showHidden = false

    private enum Phase { case idle, syncing, done }

    /// Snapshots only (`--page sync <look>`): a moment of the page to show.
    nonisolated(unsafe) static var demoLook = ""

    init() {
        let look = Self.demoLook
        _searching = State(initialValue: look == "here")
        _settingsFrom = State(initialValue: look == "picked" ? "" : nil)
        _phase = State(initialValue: look == "syncing" ? .syncing : look == "done" ? .done : .idle)
    }
    private enum Stage { case code, choose, starting, running }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Sync")
            Divider()
            ZStack(alignment: .top) {
                switch stage {
                case .code: codes.transition(.opacity)
                case .choose:
                    if let leader = leader { waitingFor(leader).transition(.opacity) } else { choose.transition(.opacity) }
                case .starting: starting.transition(.opacity)
                case .running: running.transition(.opacity)
                }
            }
            .padding(12)
            .animation(.smooth(duration: 0.3), value: stage)
        }
        // A code whenever the codes show and there's none (a code still in its minute stays, also after
        // going out and back in).
        .onAppear { codeIfNeeded() }
        .onChange(of: model.page) { codeIfNeeded() }
        .onChange(of: model.pairingCode == nil) { codeIfNeeded() }
        .onChange(of: stage) { old, new in
            if new == .code { codeIfNeeded() } else if old == .code { model.hidePairingCode(); codeProblem = nil }
        }
        // The other Mac picked and this one followed: the same check as when picking here.
        .onChange(of: model.syncSetUp) { was, now in
            guard now, !was, phase == .idle else { return }
            phase = .done
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation(.smooth(duration: 0.4)) { phase = .idle } }
        }
        .onChange(of: peers.map(\.id)) { old, new in
            // The Mac just paired showed up.
            if addingMac, new.count > old.count { addingMac = false }
        }
        // Not when the page went and came back at once (this one still sliding out as the new one came):
        // that would take the new one's code away.
        .onDisappear { rightClicks.stop() }
    }

    private func codeIfNeeded() {
        guard model.page == .sync, stage == .code, model.pairingCode == nil else { return }
        model.showPairingCode()
    }

    /// The other Macs, but not ones disconnected from.
    private var peers: [SyncPeer] { model.syncPeers.filter { !model.disconnectedMacs.contains($0.id) } }

    private var stage: Stage {
        if phase != .idle { return .starting }
        if addingMac || peers.isEmpty { return .code }
        return model.syncSetUp ? .running : .choose
    }

    /// A code went through and the other Mac's first files are on their way.
    private var waitingForMac: Bool {
        let seen = Set(peers.map(\.id))
        let justPaired = model.lastPaired.map { Date().timeIntervalSince($0) < 90 } ?? false
        return justPaired && model.linkedMacs.contains { !seen.contains($0.id) }
    }

    /// Looking, where it happened: in the box this Mac typed into, or in place of the code the other Mac typed.
    private var findingHere: Bool { searching || (waitingForMac && model.pairedByTyping == true) }
    private var findingThere: Bool { Self.demoLook == "there" || (!searching && waitingForMac && model.pairedByTyping != true) }

    // MARK: Codes

    private var codes: some View {
        VStack(spacing: 8) {
            Card {
                VStack(spacing: 4) {
                    heading("This Mac")
                    ZStack {
                        VStack(spacing: 4) {
                            Text(model.pairingCode.map { $0.prefix(3) + " " + $0.suffix(3) } ?? "––– –––")
                                .font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                                .foregroundStyle(Theme.accent)
                                .textSelection(.enabled)
                                .contentTransition(.numericText())
                                .animation(.smooth(duration: 0.3), value: model.pairingCode)
                            caption(L("Enter this code on your other Mac"))
                        }
                        .opacity(findingThere ? 0 : 1)
                        looking.opacity(findingThere ? 1 : 0)
                    }
                    .animation(.smooth(duration: 0.3), value: findingThere)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                // Top right: the seconds the code has left, in a ring that empties.
                .overlay(alignment: .topTrailing) {
                    CodeTimer(expires: model.pairingCodeExpires)
                        .opacity(findingThere ? 0 : 1)
                        .animation(.smooth(duration: 0.3), value: findingThere)
                }
            }
            Card {
                VStack(spacing: 8) {
                    heading("Other Mac")
                    ZStack {
                        VStack(spacing: 8) {
                            CodeBox(problem: { codeProblem = $0 }, searching: $searching)
                            if let codeProblem {
                                Text(codeProblem).font(.caption).foregroundStyle(.red)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .transition(.opacity)
                            } else {
                                caption(L("Or enter the code your other Mac shows"))
                            }
                        }
                        .opacity(findingHere ? 0 : 1)
                        .allowsHitTesting(!findingHere)
                        looking.opacity(findingHere ? 1 : 0)
                    }
                    .animation(.smooth(duration: 0.3), value: findingHere)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .animation(.smooth(duration: 0.3), value: codeProblem)
    }

    private var looking: some View {
        VStack(spacing: 8) {
            LevelBars()
            caption(L("Looking for the other Mac…"))
        }
    }

    // MARK: Choosing

    /// The Mac that picks how syncing starts, while this one waits: the one the code was typed on.
    private var leader: SyncPeer? {
        if Self.demoLook == "waitfor" { return peers.first }
        // Only where the code was shown, so two Macs never both wait.
        guard !chooseHere, model.pairedByTyping == false else { return nil }
        let linked = Set(model.linkedMacs.map(\.id))
        return peers.first { linked.contains($0.id) }
    }

    private func waitingFor(_ mac: SyncPeer) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: Self.thisMacSymbol)
                TravellingDots()
                Image(systemName: Self.symbol(for: mac.name))
            }
            .font(.system(size: 24))
            .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                Text(L("Waiting for %@", mac.name)).font(.system(size: 14, weight: .semibold))
                    .multilineTextAlignment(.center)
                caption(L("Choose settings and listening on %@.", mac.name))
            }
            Button(L("Choose Here")) { withAnimation(.smooth(duration: 0.3)) { chooseHere = true } }
                .buttonStyle(.pill(.normal))
                .padding(.top, 4)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 240)
    }

    private var choose: some View {
        VStack(spacing: 8) {
            Card {
                VStack(spacing: 10) {
                    heading("Settings")
                    HStack(spacing: 6) {
                        tile(L("This Mac"), symbol: Self.thisMacSymbol, picked: settingsFrom == "") { settingsFrom = "" }
                        ForEach(peers) { peer in
                            tile(peer.name, symbol: Self.symbol(for: peer.name), picked: settingsFrom == peer.id) { settingsFrom = peer.id }
                        }
                    }
                    Group {
                        if let settingsFrom {
                            comesFrom(L("Settings come from"), settingsFrom.isEmpty ? L("this Mac") : name(of: settingsFrom))
                        } else {
                            caption(L("Choose a Mac to continue"))
                        }
                    }
                    .contentTransition(.opacity)
                }
                .frame(maxWidth: .infinity)
            }
            Card {
                VStack(spacing: 10) {
                    heading("Listening")
                    HStack(spacing: 6) {
                        tile(L("This Mac"), symbol: Self.thisMacSymbol, picked: listeningFrom == model.syncMachineID) {
                            listeningFrom = model.syncMachineID
                        }
                        tile(L("Combine"), symbol: "arrow.triangle.merge", rotated: true, picked: listeningFrom == nil, nudges: false) {
                            listeningFrom = nil
                        }
                        ForEach(peers) { peer in
                            tile(peer.name, symbol: Self.symbol(for: peer.name), picked: listeningFrom == peer.id, nudges: false) {
                                listeningFrom = peer.id
                            }
                        }
                    }
                    comesFrom(L("Listening comes from"), listeningFrom.map { $0 == model.syncMachineID ? L("this Mac") : name(of: $0) }
                              ?? (peers.count > 1 ? L("all Macs") : L("both Macs")))
                        .contentTransition(.opacity)
                }
                .frame(maxWidth: .infinity)
            }
            Button(L("Start Syncing")) { start() }
                .buttonStyle(.pill(settingsFrom == nil ? .normal : .prominent, wide: true))
                .animation(.smooth(duration: 0.3), value: settingsFrom)
                .padding(.top, 2)
        }
        .animation(.smooth(duration: 0.2), value: settingsFrom)
        .animation(.smooth(duration: 0.2), value: listeningFrom)
    }

    /// A Mac (or Combine) to pick, like a card of its own: outlined in the accent when picked.
    private func tile(_ title: String, symbol: String, rotated: Bool = false, picked: Bool, nudges: Bool = true,
                      _ pick: @escaping () -> Void) -> some View {
        TileButton(title: title, symbol: symbol, rotated: rotated, picked: picked, nudged: nudges && nudge, action: pick)
    }

    private func start() {
        guard let settingsFrom else {
            withAnimation(.smooth(duration: 0.25)) { nudge = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { withAnimation(.smooth(duration: 0.4)) { nudge = false } }
            return
        }
        let listening = listeningFrom
        phase = .syncing
        // The page fades first, then the work.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            model.startSyncing(from: settingsFrom.isEmpty ? nil : settingsFrom, earlier: listening)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { phase = .done }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            phase = .idle
            self.settingsFrom = nil
            listeningFrom = nil
        }
    }

    // MARK: Starting

    private var starting: some View {
        ZStack {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: Self.thisMacSymbol)
                    TravellingDots()
                    Image(systemName: peers.count == 1 ? Self.symbol(for: peers[0].name) : "desktopcomputer")
                }
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
                caption(L("Syncing…"))
            }
            .opacity(phase == .syncing ? 1 : 0)
            VStack(spacing: 14) {
                Circle().fill(Color.green)
                    .frame(width: 56, height: 56)
                    .overlay(Image(systemName: "checkmark").font(.system(size: 25, weight: .heavy)).foregroundStyle(.white))
                    .scaleEffect(phase == .done ? 1 : 0.4)
                    .animation(.spring(duration: 0.5, bounce: 0.45), value: phase)
                Text(L("Sync complete!")).font(.system(size: 14, weight: .semibold))
            }
            .opacity(phase == .done ? 1 : 0)
        }
        .frame(maxWidth: .infinity, minHeight: 240)
        .animation(.smooth(duration: 0.35), value: phase)
    }

    // MARK: Running

    private var running: some View {
        VStack(spacing: 8) {
            Card {
                VStack(spacing: 10) {
                    TimelineView(.periodic(from: .now, by: 10)) { context in
                        VStack(spacing: 8) {
                            ForEach(Array(listed.enumerated()), id: \.element.id) { i, peer in
                                if i > 0 { Divider() }
                                peerRow(peer, now: context.date)
                                    .opacity(model.hiddenSyncMacs.contains(peer.id) ? 0.5 : 1)
                            }
                            if hiddenCount > 0 {
                                if !listed.isEmpty { Divider() }
                                Button {
                                    withAnimation(.smooth(duration: 0.35)) { showHidden.toggle() }
                                } label: {
                                    Text("\(showHidden ? L("Hide") : L("Show")) \(hiddenCount) hidden")
                                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.accent)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .animation(.smooth(duration: 0.35), value: model.hiddenSyncMacs)
            Button(L("Add Mac")) { withAnimation(.smooth(duration: 0.3)) { addingMac = true } }
                .buttonStyle(.pill(.prominent, wide: true))
                .padding(.top, 2)
        }
    }

    /// The Macs in the list: hidden ones only while shown.
    private var listed: [SyncPeer] { peers.filter { showHidden || !model.hiddenSyncMacs.contains($0.id) } }
    private var hiddenCount: Int { peers.filter { model.hiddenSyncMacs.contains($0.id) }.count }

    private func peerRow(_ peer: SyncPeer, now: Date) -> some View {
        let link = model.linkedMacs.first { $0.id == peer.id }
        let paired = model.isSnapshot || link != nil
        let connected = !(link?.isPaused ?? (Self.demoLook == "paused"))
        let hidden = model.hiddenSyncMacs.contains(peer.id)
        return HStack(spacing: 10) {
            Image(systemName: Self.symbol(for: peer.name)).font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.primary.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name).font(.system(size: 13)).lineLimit(1)
                status(of: peer, now: now)
            }
            Spacer(minLength: 8)
            // On while they sync; off disconnects for now (each Mac keeps what it has, and the row stays).
            Toggle(L("Sync with %@", peer.name), isOn: Binding(get: { connected }, set: { on in
                withAnimation(.smooth(duration: 0.3)) { model.setMacConnected(peer.id, on) }
            }))
            .labelsHidden().toggleStyle(PanelSwitchStyle())
            .disabled(!paired)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            guard paired else { return }
            if inside {
                rightClicks.start { event in
                    DispatchQueue.main.async {
                        PopupMenu.show([
                            .init(connected ? L("Disconnect") : L("Connect")) {
                                withAnimation(.smooth(duration: 0.3)) { model.setMacConnected(peer.id, !connected) }
                            },
                            .init(hidden ? L("Unhide") : L("Hide")) { setHidden(peer, !hidden) },
                            .init(L("Remove"), destructive: true) { remove(peer) },
                        ], for: event)
                    }
                    return true
                }
            } else { rightClicks.stop() }
        }
        // As on the other pages: swipe right to hide (or unhide), left to remove.
        .modifier(Swipeable(
            id: peer.id, open: $openRow,
            leading: SwipeButton(title: hidden ? L("Unhide") : L("Hide"),
                                 symbol: hidden ? "eye.fill" : "eye.slash.fill", color: nil) {
                setHidden(peer, !hidden)
            },
            trailing: SwipeButton(title: L("Remove"), symbol: "trash.fill", color: nil) { remove(peer) },
            enabled: paired,
            bleed: 9,
            snapshotOpen: Self.demoLook == "swipeleft" ? -1 : Self.demoLook == "swiperight" ? 1 : 0))
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: connected ? L("Disconnect") : L("Connect")) {
            if paired { model.setMacConnected(peer.id, !connected) }
        }
        .accessibilityAction(named: hidden ? L("Unhide") : L("Hide")) { if paired { setHidden(peer, !hidden) } }
        .accessibilityAction(named: L("Remove")) { if paired { remove(peer) } }
    }

    @ViewBuilder private func status(of peer: SyncPeer, now: Date) -> some View {
        Group {
            if model.syncBusy.contains(peer.id) {
                HStack(spacing: 5) {
                    TravellingDots(size: 4, count: 3)
                    Text(L("Syncing")).foregroundStyle(Theme.accent)
                }
            } else {
                Text(now.timeIntervalSince(peer.seen) < 60 ? L("Synced just now")
                     : L("Synced %@", peer.seen.formatted(.relative(presentation: .named))))
                    .foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .font(.system(size: 11))
        .transition(.opacity)
        .animation(.smooth(duration: 0.3), value: model.syncBusy)
    }

    private func setHidden(_ peer: SyncPeer, _ hide: Bool) {
        if hide {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = L("Hide “%@”?", peer.name)
            alert.informativeText = L("Are you sure you want to hide this Mac? You'll be disconnected from it. Both Macs keep everything synced so far.")
            alert.addButton(withTitle: L("Hide"))
            alert.addButton(withTitle: L("Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        withAnimation(.smooth(duration: 0.35)) { model.setSyncMacHidden(peer.id, hide) }
    }

    private func remove(_ peer: SyncPeer) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Remove “%@”?", peer.name)
        alert.informativeText = L("Are you sure you want to remove this Mac? You'll be disconnected, and it's taken off the list on both Macs. Both keep everything synced so far.")
        alert.addButton(withTitle: L("Remove")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        withAnimation(.smooth(duration: 0.3)) { model.removeMac(peer.id) }
    }

    // MARK: Pieces

    private func heading(_ title: String) -> some View {
        Text(L(title)).font(Theme.cardHeading).foregroundStyle(.secondary)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Settings come from **ECM Mac Studio**".
    private func comesFrom(_ lead: String, _ who: String) -> some View {
        (Text(lead + " ").foregroundStyle(.secondary) + Text(who).fontWeight(.semibold).foregroundStyle(.primary))
            .font(.system(size: 11))
            .multilineTextAlignment(.center)
    }

    private func name(of id: String) -> String {
        peers.first { $0.id == id }?.name ?? L("Other Mac")
    }

    /// A laptop for MacBooks, a desktop for the rest.
    static func symbol(for name: String) -> String {
        name.localizedCaseInsensitiveContains("MacBook") ? "laptopcomputer" : "desktopcomputer"
    }

    /// A laptop when this Mac has a battery of its own.
    static let thisMacSymbol: String = {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        let battery = sources.contains { source in
            let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
            return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
        return battery ? "laptopcomputer" : "desktopcomputer"
    }()
}

/// The seconds a code has left, inside a ring that empties over its minute; a new code fills it again.
private struct CodeTimer: View {
    let expires: Date?

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: expires == nil)) { context in
            let seconds = expires.map { max(0, $0.timeIntervalSince(context.date)) } ?? LocalLink.codeLife
            ZStack {
                Circle().stroke(Color.primary.opacity(0.12), lineWidth: 3.5)
                Circle().trim(from: 0, to: seconds / LocalLink.codeLife)
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(seconds.rounded(.up)))")
                    .font(.system(size: 9, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(width: 24, height: 24)
        }
        .opacity(expires == nil ? 0 : 1)
        .accessibilityHidden(true)
    }
}

/// One choice in a row of them: a symbol over a name (two lines at most), outlined in the accent when picked.
private struct TileButton: View {
    let title: String
    let symbol: String
    var rotated = false
    let picked: Bool
    let nudged: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 19))
                    .rotationEffect(.degrees(rotated ? 90 : 0))
                    .foregroundStyle(picked ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                    .frame(height: 22)
                Text(title).font(.system(size: 12)).lineLimit(2).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .padding(.vertical, 8).padding(.horizontal, 4)
            .background(Color.primary.opacity(hovering ? 0.08 : 0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(picked ? 1 : nudged ? 0.7 : 0), lineWidth: 1.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.smooth(duration: 0.3)) { hovering = inside } }
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}

/// Decibel's level, bouncing: while a code is being looked for.
private struct LevelBars: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(0..<5, id: \.self) { i in
                    let phase = (t / 1.0 + [0.1, 0.5, 0.25, 0.7, 0.35][i]).truncatingRemainder(dividingBy: 1)
                    let level = 0.5 - 0.5 * cos(phase * 2 * .pi)
                    Capsule().fill(Theme.accent)
                        .frame(width: 4, height: 5 + 17 * level)
                        .opacity(0.55 + 0.45 * level)
                }
            }
            .frame(height: 22, alignment: .bottom)
        }
        .accessibilityLabel(L("Looking for the other Mac…"))
    }
}

/// Dots lighting up one after another, from one Mac to the other.
struct TravellingDots: View {
    var size: CGFloat = 5
    var count = 4

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: size) {
                ForEach(0..<count, id: \.self) { i in
                    let phase = (t / 1.2 - Double(i) * 0.2 / 1.2).truncatingRemainder(dividingBy: 1)
                    let p = phase < 0 ? phase + 1 : phase
                    let glow = p < 0.3 ? p / 0.3 : max(0, 1 - (p - 0.3) / 0.4)
                    Circle().fill(Theme.accent).frame(width: size, height: size).opacity(0.25 + 0.75 * glow)
                }
            }
        }
    }
}

/// The other Mac's code, typed into a box like the shortcut boxes: six digits pair at once. The outline
/// turns the accent while typing and pairing, red when the code was wrong.
private struct CodeBox: View {
    @Environment(AppModel.self) private var model
    /// nil: paired (or typing again); otherwise what went wrong.
    let problem: (String?) -> Void
    /// While the typed code is being tried.
    @Binding var searching: Bool
    @State private var typed = ""
    @State private var hovering = false
    @State private var pairing = false
    @State private var wrong = false
    @State private var focused = false

    var body: some View {
        HStack(spacing: 6) {
            if model.isSnapshot {
                Text("000 000").font(.system(size: 20, weight: .semibold, design: .rounded)).foregroundStyle(.tertiary)
                    .frame(width: 100)
            } else {
            // AppKit's own field, so the text sits at the same height typing as not (SwiftUI's moved up a
            // few points once clicked into).
            CodeField(text: $typed, focused: $focused, wrong: wrong, enabled: !pairing)
                .frame(width: 100, height: 30)
                .opacity(hovering || focused || !typed.isEmpty ? 1 : 0.8)
                .onChange(of: typed) { _, new in
                    let digits = String(new.filter(\.isNumber).prefix(6))
                    if digits != new { typed = digits; return }
                    if wrong && !digits.isEmpty { wrong = false; problem(nil) }
                    if digits.count == 6 { pair(digits) }
                }
            }
        }
        .frame(height: 30)
        .contentShape(Rectangle())
        .onTapGesture {
            NSApp.activate(ignoringOtherApps: true)
            focused = true
        }
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.3), value: hovering)
        .animation(.smooth(duration: 0.2), value: focused)
        .animation(.smooth(duration: 0.2), value: wrong)
        .accessibilityLabel(L("Other Mac’s code"))
    }

    private func pair(_ code: String) {
        pairing = true
        searching = true
        model.pair(code: code) { result in
            pairing = false
            searching = false
            typed = ""
            switch result {
            case .success: focused = false; problem(nil)
            case .failure(.wrongCode): wrong = true; problem(L("That code didn’t match. Check it on the other Mac."))
            case .failure(.notFound):
                wrong = true
                problem(L("No Mac is showing that code. Check it, and that the other Mac has this page open."))
            }
        }
    }
}


/// The code box's field: a plain AppKit text field whose text is drawn, edited and selected in the same
/// vertically centred place, so nothing moves when it's clicked into.
private struct CodeField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let wrong: Bool
    let enabled: Bool

    private static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: 20, weight: .semibold)
        let rounded = base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor
        let digits = rounded.addingAttributes([.featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
            NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
        return NSFont(descriptor: digits, size: 20) ?? base
    }()

    final class Cell: NSTextFieldCell {
        private func centred(_ rect: NSRect) -> NSRect {
            let height = ceil(font.map { $0.ascender - $0.descender + $0.leading } ?? rect.height)
            return NSRect(x: rect.minX, y: rect.minY + floor((rect.height - height) / 2), width: rect.width, height: height)
        }
        override func titleRect(forBounds rect: NSRect) -> NSRect { centred(super.titleRect(forBounds: rect)) }
        override func drawInterior(withFrame frame: NSRect, in view: NSView) {
            super.drawInterior(withFrame: centred(frame), in: view)
        }
        override func edit(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
            super.edit(withFrame: centred(rect), in: view, editor: editor, delegate: delegate, event: event)
        }
        override func select(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
            super.select(withFrame: centred(rect), in: view, editor: editor, delegate: delegate, start: start, length: length)
        }
    }

    final class Field: NSTextField {
        override class var cellClass: AnyClass? { get { Cell.self } set {} }
        var onFocus: ((Bool) -> Void)?
        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became { onFocus?(true) }
            return became
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: CodeField
        init(_ parent: CodeField) { self.parent = parent }
        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
        func controlTextDidEndEditing(_ note: Notification) { parent.focused = false }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.alignment = .center
        field.font = Self.font
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderAttributedString = NSAttributedString(string: "000 000", attributes: [
            .font: Self.font, .foregroundColor: NSColor.tertiaryLabelColor,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .center; return p }()])
        field.delegate = context.coordinator
        field.onFocus = { [weak coordinator = context.coordinator] _ in
            DispatchQueue.main.async { coordinator?.parent.focused = true }
        }
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.textColor = wrong ? .systemRed : .labelColor
        field.isEnabled = enabled
        let isFirst = field.currentEditor() != nil
        if focused, !isFirst, let window = field.window {
            DispatchQueue.main.async { window.makeFirstResponder(field) }
        } else if !focused, isFirst {
            DispatchQueue.main.async { field.window?.makeFirstResponder(nil) }
        }
    }
}
