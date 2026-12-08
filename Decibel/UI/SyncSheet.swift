import AppKit
import SwiftUI

/// Sync, over Settings: the other Macs, pairing one with a code, and which Mac wins where they differ.
struct SyncSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    let close: () -> Void

    @State private var copied = false
    @State private var settingsFrame: CGRect = .zero
    @State private var listeningFrame: CGRect = .zero
    /// Typing the other Mac's code.
    @State private var entering = false
    @State private var typed = ""
    @State private var pairing = false
    @State private var problem: String?
    @FocusState private var codeFocused: Bool
    @State private var rightClicks = RightClickWatcher()
    @State private var hoveredMac: String?
    /// Before syncing starts: the Mac to start from ("" = this one) and whose earlier listening counts.
    @State private var startFrom: String?
    @State private var pendingEarlier: String?

    var body: some View {
        ZStack {
            Color.black.opacity(scheme == .dark ? 0.35 : 0.15)
                .contentShape(Rectangle())
                .onTapGesture { finish() }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(L("Sync with Other Macs")).font(.headline)
                    Spacer()
                    Button(L("Done")) { finish() }.buttonStyle(.pill(.prominent))
                        .keyboardShortcut(.cancelAction)
                }
                macs
                if !model.syncSetUp && !model.syncPeers.isEmpty {
                    Divider()
                    startSection
                }
                Divider()
                pairingSection
                if model.syncSetUp && !model.syncPeers.isEmpty {
                    Divider()
                    choices
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.3), radius: 20, y: 8)
            .padding(12)
            .animation(.smooth(duration: 0.3), value: model.pairingCode)
            .animation(.smooth(duration: 0.3), value: entering)
            .animation(.smooth(duration: 0.3), value: model.syncPeers)
        }
        .onDisappear { model.hidePairingCode(); rightClicks.stop() }
    }

    private func finish() {
        model.hidePairingCode()
        close()
    }

    // MARK: The other Macs

    private struct Row: Identifiable { let id: String; let name: String; let detail: String; let paired: Bool }

    /// Found ones (through iCloud or paired), and paired ones that haven't sent anything yet.
    private var rows: [Row] {
        let linked = Set(model.linkedMacs.map(\.id))
        var out = model.syncPeers.map {
            Row(id: $0.id, name: $0.name,
                detail: model.syncSetUp ? L("Synced %@", $0.seen.formatted(.relative(presentation: .named))) : L("Found"),
                paired: linked.contains($0.id))
        }
        for mac in model.linkedMacs where !out.contains(where: { $0.id == mac.id }) {
            out.append(Row(id: mac.id, name: mac.name, detail: L("Waiting for it on this network"), paired: true))
        }
        return out
    }

    @ViewBuilder
    private var macs: some View {
        let rows = rows
        if rows.isEmpty {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L("Looking for your other Macs…")).font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                OutlineLink(title: copied ? L("Copied") : L("Copy Link")) { copyLink() }
            }
            .frame(minHeight: 30)
        } else {
            VStack(spacing: 6) {
                ForEach(rows) { row in
                    HStack(spacing: 10) {
                        Image(systemName: "laptopcomputer").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Theme.accent))
                        VStack(alignment: .leading, spacing: 0) {
                            Text(row.name).font(.system(size: 13)).lineLimit(1)
                            Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    // A Mac paired with a code: right-click to forget it.
                    .onHover { inside in
                        guard row.paired else { return }
                        if inside {
                            hoveredMac = row.id
                            rightClicks.start { event in
                                DispatchQueue.main.async {
                                    PopupMenu.show([.init(L("Forget"), destructive: true) { forget(row) }], for: event)
                                }
                                return true
                            }
                        } else if hoveredMac == row.id {
                            hoveredMac = nil
                            rightClicks.stop()
                        }
                    }
                    .accessibilityAction(named: L("Forget")) { if row.paired { forget(row) } }
                }
            }
        }
    }

    private func forget(_ row: Row) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Forget “%@”?", row.name)
        alert.informativeText = L("This Mac stops syncing with it, and its listening goes from here.")
        alert.addButton(withTitle: L("Forget")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        withAnimation(.smooth(duration: 0.3)) { model.forgetLinkedMac(row.id) }
    }

    private func copyLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Uninstaller.downloadPage.absoluteString, forType: .string)
        withAnimation(.smooth(duration: 0.3)) { copied = true }
    }

    // MARK: Pairing with a code

    @ViewBuilder
    private var pairingSection: some View {
        if let code = model.pairingCode {
            // This Mac's code, big, for the other Mac to type.
            VStack(spacing: 6) {
                Text(code.prefix(3) + " " + code.suffix(3))
                    .font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                    .textSelection(.enabled)
                Text(L("Type this code on the other Mac.")).font(.caption).foregroundStyle(.secondary)
                Button(L("Cancel")) { model.hidePairingCode() }.buttonStyle(.pill())
            }
            .frame(maxWidth: .infinity)
            .transition(.opacity)
        } else if entering {
            VStack(spacing: 6) {
                TextField("", text: $typed, prompt: Text("000 000"))
                    .textFieldStyle(.plain)
                    .font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                    .multilineTextAlignment(.center)
                    .focused($codeFocused)
                    .disabled(pairing)
                    .onChange(of: typed) { _, new in
                        let digits = String(new.filter(\.isNumber).prefix(6))
                        if digits != new { typed = digits }
                        problem = nil
                        if digits.count == 6 { pair(digits) }
                    }
                    .onAppear {
                        NSApp.activate(ignoringOtherApps: true)
                        DispatchQueue.main.async { codeFocused = true }
                    }
                    .onExitCommand { entering = false }
                if pairing {
                    ProgressView().controlSize(.small)
                } else {
                    Text(problem ?? L("The code on the other Mac.")).font(.caption)
                        .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                }
                Button(L("Cancel")) { entering = false; typed = "" }.buttonStyle(.pill())
            }
            .frame(maxWidth: .infinity)
            .transition(.opacity)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(SyncEngine.isAvailable
                     ? L("Macs on your Apple Account find each other through iCloud. Others pair with a code.")
                     : L("Pair with a code. With iCloud Drive on, Macs on your Apple Account find each other too."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("Show Code")) { model.showPairingCode() }.buttonStyle(.pill(wide: true))
                    Button(L("Enter Code")) { typed = ""; problem = nil; entering = true }.buttonStyle(.pill(wide: true))
                }
            }
            .transition(.opacity)
        }
    }

    private func pair(_ code: String) {
        pairing = true
        model.pair(code: code) { result in
            pairing = false
            switch result {
            case .success:
                withAnimation(.smooth(duration: 0.3)) { entering = false; typed = "" }
            case .failure(.wrongCode):
                problem = L("That's not the code. Try again.")
                typed = ""
            case .failure(.notFound):
                problem = L("No Mac showing a code was found on this network.")
                typed = ""
            }
        }
    }

    // MARK: Starting

    /// Which Mac everything starts from, and whose earlier listening counts; nothing is shared before Start.
    private var startSection: some View {
        let chosen = startFrom ?? model.syncPeers.first?.id ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            Text(L("Start with the settings and calibration of")).font(.caption).foregroundStyle(.secondary)
            VStack(spacing: 2) {
                choice(L("This Mac"), id: "", chosen: chosen)
                ForEach(model.syncPeers) { peer in choice(peer.name, id: peer.id, chosen: chosen) }
            }
            row("Earlier listening") {
                Button { listeningMenu() } label: { PillLabel(title: listeningLabel, weight: .semibold) }
                    .buttonStyle(.plain).fixedSize()
                    .background(frameReader($listeningFrame))
            }
            Button(L("Start Syncing")) {
                withAnimation(.smooth(duration: 0.3)) {
                    model.startSyncing(from: chosen.isEmpty ? nil : chosen, earlier: pendingEarlier)
                }
            }
            .buttonStyle(.pill(.prominent, wide: true))
        }
    }

    private func choice(_ title: String, id: String, chosen: String) -> some View {
        Button { withAnimation(.smooth(duration: 0.2)) { startFrom = id } } label: {
            HStack(spacing: 8) {
                Image(systemName: chosen == id ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(chosen == id ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                Text(title).font(.system(size: 13)).lineLimit(1)
                Spacer()
            }
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Where they differ

    private var choices: some View {
        VStack(spacing: 0) {
            row("Settings and calibration") {
                Button { settingsMenu() } label: { PillLabel(title: L("Newest change"), weight: .semibold) }
                    .buttonStyle(.plain).fixedSize()
                    .background(frameReader($settingsFrame))
            }
            row("Earlier listening") {
                Button { listeningMenu() } label: { PillLabel(title: listeningLabel, weight: .semibold) }
                    .buttonStyle(.plain).fixedSize()
                    .background(frameReader($listeningFrame))
            }
        }
    }

    private func row(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack {
            Text(L(title)).font(.system(size: 13))
            Spacer()
            trailing()
        }
        .frame(minHeight: 30)
    }

    private func frameReader(_ frame: Binding<CGRect>) -> some View {
        GeometryReader { g in
            Color.clear.onAppear { frame.wrappedValue = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame.wrappedValue = f }
        }
    }

    private func peerName(_ id: String) -> String {
        model.syncPeers.first { $0.id == id }?.name ?? L("Other Mac")
    }

    /// The newest change wins; or, once, every Mac starts from one Mac's settings.
    private func settingsMenu() {
        let menu = NSMenu()
        let newest = ClosureMenuItem(L("Newest change wins")) {}
        newest.state = .on
        menu.addItem(newest)
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Use This Mac’s Everywhere")) {
            guard confirm(L("Use this Mac’s settings on all your Macs?"),
                          L("Calibration, EQ and settings on your other Macs are replaced with this Mac’s."),
                          button: L("Use This Mac’s")) else { return }
            model.syncUseThisMac()
        })
        for peer in model.syncPeers {
            menu.addItem(ClosureMenuItem(L("Use %@’s Here", peer.name)) {
                guard confirm(L("Use %@’s settings on this Mac?", peer.name),
                              L("Calibration, EQ and settings here are replaced with %@’s.", peer.name),
                              button: L("Use %@’s", peer.name)) else { return }
                model.syncAdopt(from: peer.id)
            })
        }
        PanelMenu.popUp(menu, below: settingsFrame, trailing: true)
    }

    /// Before Start, the pick waits here; after, it's the shared setting.
    private var earlierMac: String? { model.syncSetUp ? model.earlierListeningMac : pendingEarlier }

    private func setEarlier(_ mac: String?) {
        if model.syncSetUp { model.keepEarlierListening(from: mac) } else { pendingEarlier = mac }
    }

    private var listeningLabel: String {
        guard let mac = earlierMac else { return model.syncPeers.count > 1 ? L("All Macs") : L("Both Macs") }
        return mac == model.syncMachineID ? L("This Mac") : peerName(mac)
    }

    /// Listening from before now: every Mac's added up, or only one Mac's (from now on, all of it counts).
    private func listeningMenu() {
        let menu = NSMenu()
        let current = earlierMac
        func item(_ title: String, _ mac: String?) {
            let i = ClosureMenuItem(title) { if current != mac { setEarlier(mac) } }
            i.state = current == mac ? .on : .off
            menu.addItem(i)
        }
        item(model.syncPeers.count > 1 ? L("All Macs Added Up") : L("Both Macs Added Up"), nil)
        menu.addItem(.separator())
        item(L("Only This Mac’s"), model.syncMachineID)
        for peer in model.syncPeers { item(L("Only %@’s", peer.name), peer.id) }
        if let current, current != model.syncMachineID, !model.syncPeers.contains(where: { $0.id == current }) {
            item(L("Only %@’s", peerName(current)), current)
        }
        PanelMenu.popUp(menu, below: listeningFrame, trailing: true)
    }

    private func confirm(_ title: String, _ text: String, button: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

}

/// A small word in a thin box (Copy Link), white outline under the pointer.
private struct OutlineLink: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .frame(minHeight: 22)
                .background {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(hovering ? 1 : 0.25), lineWidth: 1.5)
                }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
                .animation(.smooth(duration: 0.3), value: hovering)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}
