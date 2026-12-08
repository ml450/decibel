import AppKit
import SwiftUI

/// Setting up sync step by step, then which Mac wins where they differ.
struct SyncPage: View {
    @Environment(AppModel.self) private var model
    @State private var copied = false
    @State private var settingsFrame: CGRect = .zero
    @State private var listeningFrame: CGRect = .zero

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Sync")
            Divider()
            // iCloud Drive can be turned on while this is open: look again every couple of seconds.
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                VStack(spacing: 8) {
                    steps
                    if model.syncEnabled && !model.syncPeers.isEmpty { choices }
                }
                .padding(12)
            }
        }
    }

    // MARK: Steps

    private var steps: some View {
        let drive = SyncEngine.isAvailable
        let found = model.syncEnabled && !model.syncPeers.isEmpty
        return SectionCard(title: "Set Up") {
            step(1, "Turn on iCloud Drive", done: drive) {
                if !drive {
                    Button(L("Open")) {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings")!)
                    }
                    .buttonStyle(.pill())
                }
            }
            Divider()
            step(2, "Install it on the other Mac", done: found) {
                if !found {
                    Button(L(copied ? "Copied" : "Copy Link")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Uninstaller.downloadPage.absoluteString, forType: .string)
                        withAnimation(.smooth(duration: 0.3)) { copied = true }
                    }
                    .buttonStyle(.pill())
                }
            }
            Divider()
            step(3, "Turn on sync on this Mac", done: model.syncEnabled) {
                Toggle(L("Sync"), isOn: Binding(get: { model.syncEnabled }, set: { on in
                    if on && !SyncEngine.isAvailable { Self.askForICloudDrive(); return }
                    model.syncEnabled = on
                }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.accent)
            }
            Divider()
            step(4, found ? L("Syncing with %@", names) : L("Turn it on there too"), done: found, localized: true) {
                if model.syncEnabled && !found { ProgressView().controlSize(.small) }
            }
        }
    }

    private var names: String {
        ListFormatter.localizedString(byJoining: model.syncPeers.map(\.name))
    }

    private func step(_ n: Int, _ title: String, done: Bool, localized: Bool = false,
                      @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(done ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.12)))
                if done {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.onAccent)
                } else {
                    Text("\(n)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 20, height: 20)
            .animation(.smooth(duration: 0.3), value: done)
            Text(localized ? title : L(title)).font(.system(size: 13)).lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .frame(minHeight: 30)
    }

    // MARK: Where they differ

    private var choices: some View {
        SectionCard(title: "When They Differ") {
            row("Settings and calibration") {
                Button { settingsMenu() } label: { PillLabel(title: L("Newest change"), weight: .semibold) }
                    .buttonStyle(.plain).fixedSize()
                    .background(frameReader($settingsFrame))
            }
            Divider()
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

    private var listeningLabel: String {
        guard let mac = model.earlierListeningMac else { return model.syncPeers.count > 1 ? L("All Macs") : L("Both Macs") }
        return mac == model.syncMachineID ? L("This Mac") : peerName(mac)
    }

    /// Listening from before now: every Mac's added up, or only one Mac's (from now on, all of it counts).
    private func listeningMenu() {
        let menu = NSMenu()
        let current = model.earlierListeningMac
        func item(_ title: String, _ mac: String?) {
            let i = ClosureMenuItem(title) { if current != mac { model.keepEarlierListening(from: mac) } }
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

    static func askForICloudDrive() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Turn on iCloud Drive")
        alert.informativeText = L("Decibel syncs through iCloud Drive. Turn it on in System Settings, under your Apple Account, then try again.")
        alert.runModal()
    }
}
