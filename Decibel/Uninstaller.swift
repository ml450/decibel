import AppKit
import ServiceManagement

/// "Uninstall Decibel…" in the settings menu. Everything goes to the Bin, so it can be undone.
@MainActor
enum Uninstaller {
    static let downloadPage = URL(string: "https://ml450.github.io/decibel/")!

    static func confirmAndUninstall(model: AppModel) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Uninstall Decibel?")
        alert.informativeText = L("Decibel is moved to the Bin, and its login item, audio permission and settings are removed.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Uninstall")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L("Keep my listening history and calibrations")
        alert.suppressionButton?.state = .on
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        model.flush()
        uninstall(keepHistory: alert.suppressionButton?.state == .on)
    }

    /// What uninstalling removes, in order. `dryRun` only logs and prints the steps.
    static func uninstall(keepHistory: Bool, dryRun: Bool = false) {
        let bundleID = Bundle.main.bundleIdentifier ?? "local.hearing.app"
        let app = Bundle.main.bundleURL
        let data = DecibelStore.defaultDirectory

        func step(_ description: String, _ action: () throws -> Void) {
            if dryRun {
                print("would: \(description)")
                return
            }
            do {
                try action()
                log.info("Uninstall: \(description, privacy: .public)")
            } catch {
                log.error("Uninstall: \(description, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        step("remove the login item") { try SMAppService.mainApp.unregister() }
        step("reset the audio permission for \(bundleID)") {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", "All", bundleID]
            try p.run()
            p.waitUntilExit()
        }
        if keepHistory {
            if dryRun { print("keep: listening history in \(data.path)") }
        } else {
            step("move \(data.path) to the Bin") { try FileManager.default.trashItem(at: data, resultingItemURL: nil) }
        }
        step("remove settings (\(bundleID))") { UserDefaults.standard.removePersistentDomain(forName: bundleID) }

        if dryRun {
            print("would: move \(app.path) to the Bin and quit")
            return
        }
        NSWorkspace.shared.recycle([app]) { _, error in
            if let error { log.error("Uninstall: moving the app failed: \(error.localizedDescription, privacy: .public)") }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

/// "Share Decibel" in the settings menu: a link to the download page.
@MainActor
enum ShareDecibel {
    static let message = "Decibel viser hvor høyt du hører, rett i menylinjen på Macen."

    static func copyLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Uninstaller.downloadPage.absoluteString, forType: .string)
    }

    /// Copy Link / Messages / Mail / AirDrop, dropping down from under the Share button like any Mac menu.
    /// `button` is the button's frame in the hosting view, measured from the top (PanelRoot.space).
    static func showMenu(below button: CGRect) {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(L("Copy Link")) { copyLink() })
        menu.addItem(ClosureMenuItem(L("Messages")) { share(via: .composeMessage) })
        menu.addItem(ClosureMenuItem(L("Mail")) { share(via: .composeEmail) })
        menu.addItem(ClosureMenuItem("AirDrop") { share(via: .sendViaAirDrop) })
        PanelMenu.popUp(menu, below: button, width: max(menu.size.width, 120), centred: true)
    }

    static func hostingView(in view: NSView) -> NSView? {
        if String(describing: type(of: view)).hasPrefix("NSHostingView") { return view }
        for sub in view.subviews { if let found = hostingView(in: sub) { return found } }
        return nil
    }

    static func share(via name: NSSharingService.Name) {
        guard let service = NSSharingService(named: name) else { return copyLink() }
        service.subject = "Decibel"
        let items: [Any] = name == .sendViaAirDrop ? [Uninstaller.downloadPage] : [message, Uninstaller.downloadPage]
        if service.canPerform(withItems: items) {
            NSApp.activate(ignoringOtherApps: true)
            service.perform(withItems: items)
        } else {
            copyLink()
        }
    }
}

/// An AppKit menu dropping down from a pill in the panel. `button` is the pill's frame in the hosting
/// view, measured from the top (PanelRoot.space).
enum PanelMenu {
    static func popUp(_ menu: NSMenu, below button: CGRect, width: CGFloat? = nil, centred: Bool = false,
                      trailing: Bool = false) {
        guard let host = NSApp.keyWindow?.contentView.flatMap(ShareDecibel.hostingView(in:)), button != .zero else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            return
        }
        // At least as wide as the button; the menu's own width once that's set, for lining it up.
        if let width { menu.minimumWidth = width }
        let w = menu.size.width
        let x = centred ? button.midX - w / 2 : trailing ? button.maxX - w : button.minX
        // A clear gap under the pill (the menu's own top edge sits a little above the point given).
        let gap: CGFloat = 10
        let y = host.isFlipped ? button.maxY + gap : host.bounds.height - button.maxY - gap
        menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: host)
    }

    /// "Title" and "value" with the values lined up on the right, like a menu's shortcuts.
    static func columns(_ rows: [(title: String, value: String)]) -> [NSAttributedString] {
        let font = NSFont.menuFont(ofSize: 0)
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let titles = rows.map { width($0.title) }.max() ?? 0
        let values = rows.map { width($0.value) }.max() ?? 0
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: ceil(titles + 24 + values))]
        return rows.map {
            NSAttributedString(string: "\($0.title)\t\($0.value)", attributes: [.font: font, .paragraphStyle: style])
        }
    }
}

/// NSMenuItem that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func run() { handler() }
}
