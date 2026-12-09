import AppKit
import SwiftUI

/// Plain AppKit entry point. The SwiftUI `App` lifecycle swallows the "reopen" event that is sent when
/// you launch an already-running menu bar app from Spotlight, Finder or the Dock.
@main
enum DecibelMain {
    static func main() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.mainMenu = AppDelegate.makeMainMenu()
            app.run()
            _ = delegate
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var model: AppModel!
    private var statusItem: StatusItemController!
    private let popover = NSPopover()
    private var outsideClickMonitor: Any?
    private var spaceMonitor: Any?
    /// On Loudness, a click outside closes on release, and only if it didn't start a drag: dragging a
    /// file from Finder onto the card must not close the panel it's going to.
    private var closeOnRelease: Timer?
    private var dragCount = 0
    private var allowClose = false
    private var controlMonitors: [Any] = []
    private var pinTimer: Timer?
    private var heldKeys = HeldKeys()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--selftest") {
            exit(SelfTest.run() ? 0 : 1)
        }
        // `--volumes`: what Decibel reads as each output's volume, and from where (for checking new devices).
        if CommandLine.arguments.contains("--volumes") {
            for d in OutputDeviceMonitor.outputDevices() {
                let v = OutputDeviceMonitor.volume(of: d.id)
                print("\(d.name) [\(d.transport.label)]: source \(v.source), slider \(String(format: "%.2f", v.scalar)), "
                      + "\(v.decibels.map { String(format: "%.1f dB", $0) } ?? "off")\(v.muted ? ", muted" : "")")
            }
            exit(0)
        }
        // `--gamehub [seconds]`: listen to the GameHub without changing anything, and print what it says.
        if let i = CommandLine.arguments.firstIndex(of: "--gamehub") {
            let seconds = CommandLine.arguments.dropFirst(i + 1).first.flatMap(Double.init) ?? 20
            GameHubProbe.run(seconds: seconds)
            return
        }
        // `--hud-demo`: the volume bubble the GameHub's keys show, going down, off and up again.
        if CommandLine.arguments.contains("--hud-demo") {
            VolumeHUD.runDemo()
            return
        }
        if CommandLine.arguments.contains("--uninstall-dry-run") {
            Uninstaller.uninstall(keepHistory: !CommandLine.arguments.contains("--delete-history"), dryRun: true)
            exit(0)
        }

        do {
            DecibelStore.migrateLegacyDirectory()
            let store = try DecibelStore()
            // Settings kept with the history come back before anything reads them; checks and renders
            // leave the database's copy alone.
            store.restoreSettings()
            let checking = ["--snapshot", "--selftest"].contains(where: CommandLine.arguments.contains)
            // Hidden: opens Sony's control channel (init and read EQ only), writes what happens to a file, quits.
            if let i = CommandLine.arguments.firstIndex(of: "--sony-probe"), i + 1 < CommandLine.arguments.count {
                let path = CommandLine.arguments[i + 1]
                var lines: [String] = []
                let sony = SonyHeadset()
                sony.trace = { lines.append($0) }
                let outputs = OutputDeviceMonitor.connectedOutputUIDs()
                lines.append("outputs: \(outputs.sorted())")
                lines.append("supports: \(outputs.filter { sony.supports($0) }.sorted())")
                sony.follow(connected: outputs)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    lines.append("state: \(sony.state), eq: \(sony.equalizer.eq.map { "\($0)" } ?? "none")")
                    try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
                    exit(0)
                }
                return
            }
            if !checking { store.keepSettings() }
            model = AppModel(store: store)
        } catch {
            let alert = NSAlert()
            alert.messageText = L("Decibel couldn't open its database")
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        // `--snapshot out.png [--demo] [--range M] [light]` renders the panel to a PNG and exits
        // (design checks; `--demo` uses a throwaway database with a sample month for screenshots).
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let dark = !args.contains("light")
            NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            if args.contains("--fresh"), let fresh = try? DemoData.makeFreshStore() {
                model = AppModel(store: fresh)
                model.isSnapshot = true
                model.applyFresh()
            } else if args.contains("--demo"), let demo = try? DemoData.makeStore() {
                model = AppModel(store: demo)
                model.isSnapshot = true
                model.applyDemo()
                model.nowPlaying.applyDemo()
            } else {
                model.isSnapshot = true
                model.loadCurrentDevice()
            }
            if let r = args.firstIndex(of: "--range"), r + 1 < args.count, let range = TimeRange(rawValue: args[r + 1]) {
                model.range = range
            }
            if args.contains("--page"), args.contains("settings") { model.page = .settings }
            if args.contains("--page"), args.contains("sync") {
                model.page = .sync
                // `--page sync pair`: no other Mac yet, just the codes.
                let looks = ["here", "there", "picked", "syncing", "done", "offline", "busy", "two", "paused", "swipeleft", "swiperight", "waitfor"]
                let look = looks.first { args.contains($0) } ?? ""
                SyncPage.demoLook = look
                model.demoSync(found: !args.contains("pair") && look != "here" && look != "there",
                               running: args.contains("running"), look: look)
            }
            if args.contains("nearby") {
                model.nearbyBluetooth = [NearbyDevice(uid: "11-22-33-44-55-66:output", name: "JBL Flip 6"),
                                         NearbyDevice(uid: "11-22-33-44-55-67:output", name: "WH-1000XM6")]
            }
            if args.contains("--page"), args.contains("history") {
                model.page = .loudnessHistory
                model.reloadStats()
                if args.contains("entry"), let id = model.loudnessHistory.first?.id { model.page = .loudnessEntry(id) }
            }
            OffsetDefaults.shared.persists = false
            if args.contains("--page"), args.contains("gamehub") { model.applyGameHubDemo() }
            if args.contains("--page"), args.contains("sony"), let uid = model.device?.uid { model.sony.applyDemo(uid: uid) }
            if args.contains("--page"), args.contains("device"), let uid = model.device?.uid {
                model.page = .device(uid)
                model.statsDevice = uid
            }
            if args.contains("--page"), args.contains("wired") {
                model.applyWiredDemo()
            }
            // `--page device dt990`: a DT 990 PRO's page, with its Ω switch.
            if args.contains("--page"), args.contains("dt990") {
                model.applyJackDemo()
                model.page = .device("demo-jack")
            }
            if args.contains("--page"), args.contains("calibrate"), let uid = model.device?.uid {
                model.page = .calibrate
                model.calibratePreselect = args.contains("wired") ? "demo-omni" : uid
            }
            if let a = args.firstIndex(of: "--accent"), a + 1 < args.count, let c = AccentChoice(rawValue: args[a + 1]) {
                Appearance.shared.persists = false
                Appearance.shared.accent = c
            }
            if args.contains("--page"), args.contains("loudness") {
                model.page = .loudness
                if args.contains("--demo") { model.applyDemoLoudness() }
                if args.contains("--notice") {
                    model.loudnessNotice = "Paused because you changed the target. Resume to continue, or reset to start over."
                }
            }
            if let b = args.firstIndex(of: "--back"), b + 1 < args.count, let n = Int(args[b + 1]) {
                for _ in 0..<n { model.shiftPeriod(-1) }
            }
            model.reloadStats()
            if let h = args.firstIndex(of: "--hover"), h + 1 < args.count, let n = Int(args[h + 1]),
               model.summary.buckets.indices.contains(n) {
                model.hoveredBucket = model.summary.buckets[n].start
            }
            // Stand-in for the popover material, which ImageRenderer can't draw.
            if args.contains("--page"), args.contains("jack") { model.applyJackDemo() }
            let renderer = args.contains("--page") && args.contains("hud")
                ? ImageRenderer(content: AnyView(VolumeHUD.snapshot(dark: dark)))
                : args.contains("--page") && args.contains("jack")
                ? ImageRenderer(content: AnyView(JackPrompt.snapshot(model: model, dark: dark)))
                : ImageRenderer(content: AnyView(PanelView().environment(model)
                    .background(dark ? Color(white: 0.16) : Color(white: 0.93))
                    .environment(\.colorScheme, dark ? .dark : .light)))
            renderer.scale = 3
            if let tiff = renderer.nsImage?.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: args[i + 1]))
            }
            exit(0)
        }

        Updater.forgetBetaSettings()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        // We size the popover ourselves, from the panel's height (see resizePanel). Left to the hosting
        // controller, the content view grew before the window did, so the whole panel poked up past its
        // top edge and then came back down (Show hidden).
        let host = NSHostingController(rootView: PanelRoot().environment(model))
        host.sizingOptions = []
        popover.contentViewController = host
        popover.contentSize = NSSize(width: PanelView.width,
                                     height: NSHostingView(rootView: PanelView().environment(model)).fittingSize.height)
        PanelView.onHeight = { [weak self] height in self?.resizePanel(to: height) }

        statusItem = StatusItemController()
        statusItem.reserveLevel = model.showLevelInMenuBar   // full width from the start: nothing to grow into
        statusItem.onResize = { [weak self] in
            guard let self, self.popover.isShown else { return }
            self.reanchorPanel()
            // The menu bar moves the item a moment after its width changes: look again once it has.
            for delay in [0.05, 0.2] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.popover.isShown else { return }
                    self.reanchorPanel()
                }
            }
        }
        statusItem.item.button?.target = self
        statusItem.item.button?.action = #selector(togglePanel)
        model.onLiveChange = { [weak self] in self?.updateStatusItem() }
        model.openPanel = { [weak self] in self?.showPanel() }
        Appearance.shared.onChange = { [weak self] in self?.updateStatusItem() }
        updateStatusItem()

        model.start()
        model.updateSync()
        model.doubleControl.onDoubleTap = { [weak self] in
            guard let self, !self.model.recordingShortcut else { return }
            self.togglePanel()
        }
        model.refreshKeyAccess(askOnce: true)

        // `--loudness-test N [--loudness-source App]`: measure for N seconds and log the result (tests the whole chain).
        if let i = CommandLine.arguments.firstIndex(of: "--loudness-test"), i + 1 < CommandLine.arguments.count,
           let seconds = Double(CommandLine.arguments[i + 1]) {
            if let s = CommandLine.arguments.firstIndex(of: "--loudness-source"), s + 1 < CommandLine.arguments.count {
                model.loudnessSource = CommandLine.arguments[s + 1]
            }
            model.startLoudness()
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                let r = self.model.loudness
                log.info("loudness-test: integrated \(r?.integrated ?? .nan) LUFS, true peak \(r?.truePeak ?? .nan) dBTP, \(r?.seconds ?? 0) s")
                self.model.stopLoudness()
            }
        }

        // `--install-update`: what the Install button does, for testing the update path from Terminal.
        if CommandLine.arguments.contains("--install-update") {
            Task {
                await model.updater.check()
                guard model.updater.updateAvailable else {
                    log.info("install-update: no newer version (\(String(describing: self.model.updater.state), privacy: .public))")
                    return
                }
                log.info("install-update: installing")
                await model.updater.install(beforeQuit: { self.model.flush() })
            }
        }
        model.configureLoginItemOnFirstRun()

        // Back from a language switch: straight to Settings, where it was picked.
        if UserDefaults.standard.bool(forKey: "openSettingsOnLaunch") {
            UserDefaults.standard.removeObject(forKey: "openSettingsOnLaunch")
            model.page = .settings
        }
        // Open the panel whenever you launch the app yourself; stay quiet when started at login.
        // `--background`: started like at login, with just the ear (for trying the menu bar item).
        let quiet = launchedAtLogin || CommandLine.arguments.contains("--background")
        if model.captureState == .needsPermission || !quiet {
            showPanel()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.syncNow()
    }

    /// Launching the app again (Spotlight, Finder, Dock) opens the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    private var launchedAtLogin: Bool {
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == kAEOpenApplication,
           event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem {
            return true
        }
        // SMAppService login items don't always carry that flag. The Dock starts with every login,
        // so if it is under two minutes old, this is a login launch.
        let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        if let started = dock?.launchDate, Date().timeIntervalSince(started) < 120 { return true }
        return false
    }

    // MARK: Panel

    @objc private func togglePanel() {
        if popover.isShown { allowClose = true; popover.performClose(nil) } else { showPanel() }
    }

    /// The pin shortcut (Control unless changed in Settings: one or two keys) held for a moment, with
    /// nothing else, pins the panel open, or unpins it if it's pinned; held during a click elsewhere, it
    /// only ever pins. Another key joining in (a shortcut) calls it off.
    private func keyEvent(_ event: NSEvent) {
        let code = event.keyCode
        let flag = KeyCombo.modifierFlag(code)
        let change = heldKeys.feed(code: code, isModifier: flag != nil,
                                   flagSet: flag.map { event.modifierFlags.contains($0) } ?? false,
                                   keyDown: event.type == .keyDown, at: event.timestamp)
        if case .none = change { return }
        pinTimer?.invalidate()
        pinTimer = nil
        guard let combo = model.pinCombo, !model.recordingShortcut, popover.isShown,
              heldKeys.held == combo.codes, heldKeys.chord == combo.codes else { return }
        let unpin = model.panelPinned
        pinTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pin(!unpin) }
        }
    }

    /// The pin shortcut is down right now.
    private var pinHeld: Bool {
        guard let combo = model.pinCombo else { return false }
        return heldKeys.held == combo.codes
    }

    private func pin(_ on: Bool = true) {
        guard popover.isShown, model.panelPinned != on else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        withAnimation(.smooth(duration: 0.25)) { model.panelPinned = on }
    }

    private func showPanel(attempt: Int = 0) {
        guard let button = statusItem?.item.button, !popover.isShown else { return }
        // Right after launch the status item isn't laid out yet: its window can be visible but still parked
        // at (0, 0), and the panel would open in the bottom-left corner. Wait until it sits in the menu bar.
        guard let w = button.window, w.isVisible, w.frame.height > 0, let screen = w.screen,
              w.frame.maxY >= screen.frame.maxY - 1, w.frame.minX > screen.frame.minX else {
            if attempt < 50 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.showPanel(attempt: attempt + 1) }
            }
            return
        }
        model.reloadStats()
        model.wake()   // opening the panel resumes a silence pause, so the level is live
        model.updater.checkIfStale()
        model.refreshKeyAccess()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: statusItem.earRect, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// Where the window's height is heading while it glides there.
    private var panelTarget: CGFloat?
    private var panelChrome: CGFloat = 0

    /// The window follows the panel's height. Closed, it just takes it. Open, its bottom edge glides there
    /// along with the panel's own animations (top edge fixed under the menu bar), so the edge moves with
    /// the rows instead of jumping ahead or snapping after them.
    private func resizePanel(to height: CGFloat) {
        let size = NSSize(width: PanelView.width, height: height)
        guard popover.isShown, let window = popover.contentViewController?.view.window else {
            panelTarget = nil
            if abs(popover.contentSize.height - height) > 0.5 { popover.contentSize = size }
            return
        }
        let current = panelTarget ?? popover.contentSize.height
        guard abs(current - height) > 0.5 else { return }
        // The window is the content plus the popover's arrow and edges; only the content part changes.
        if panelTarget == nil { panelChrome = window.frame.height - popover.contentSize.height }
        panelTarget = height
        let chrome = panelChrome
        var frame = window.frame
        let newHeight = height + chrome
        frame.origin.y = frame.maxY - newHeight
        frame.size.height = newHeight
        // The footer sits on this edge, so it should move like the rows. Growing, it follows SwiftUI's
        // .smooth(duration: 0.35) (the curve below is that spring, to within about 1%); shrinking, a little
        // behind the content (slower, gentle start) so the edge never cuts into it.
        let growing = height > current
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = growing ? 0.35 : 0.37
            ctx.timingFunction = growing ? CAMediaTimingFunction(controlPoints: 0.2, 0.15, 0.25, 1)
                                         : CAMediaTimingFunction(controlPoints: 0.35, 0, 0.25, 1)
            ctx.allowsImplicitAnimation = true
            window.animator().setFrame(frame, display: true)
        }, completionHandler: { [weak self] in
            guard let self, self.panelTarget == height else { return }
            self.panelTarget = nil
            // Tell the popover too (nothing moves: it's already that size), so it re-anchors at this height.
            self.popover.contentSize = size
        })
    }

    func popoverWillShow(_ notification: Notification) {
        statusItem.holdWidth = true
        model.loadPairedBluetooth()
    }

    func popoverDidShow(_ notification: Notification) {
        // While open, size changes (a page, hidden devices) apply at once: AppKit animating the window while
        // SwiftUI animates the content made the whole panel bounce. Opening and closing still animate.
        popover.animates = false
        darkenPopoverGlass()
        model.nowPlaying.startPolling()
        // `.transient` only closes when macOS notices we lost focus, which doesn't always happen when you
        // click another menu bar item (Control Center, volume…). Close on any click outside us instead.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            let right = event.type == .rightMouseDown
            let control = MainActor.assumeIsolated { [weak self] in self?.pinHeld ?? false }
            MainActor.assumeIsolated {
                guard let self else { return }
                if control { self.pin(); return }
                if self.model.panelPinned { return }
                if right { self.allowClose = true }
                self.popover.performClose(nil)
            }
        }
        controlMonitors = [
            NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] event in
                MainActor.assumeIsolated { self?.keyEvent(event) }
                return event
            },
            NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] event in
                MainActor.assumeIsolated { self?.keyEvent(event) }
            },
        ].compactMap { $0 }
        // Space plays or pauses what's playing, like in Music, unless a text field is being typed in.
        spaceMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 49, !event.isARepeat,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.popover.isShown, !(NSApp.keyWindow?.firstResponder is NSText),
                      self.model.nowPlaying.track != nil else { return false }
                self.model.nowPlaying.togglePlayPause()
                return true
            }
            return handled ? nil : event
        }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        if model.panelPinned && !allowClose { return false }
        if allowClose || model.page != .loudness || NSEvent.pressedMouseButtons & 1 == 0 {
            allowClose = false
            closeOnRelease?.invalidate()
            closeOnRelease = nil
            popover.animates = true
            return true
        }
        // The button is still down: wait for the release. A drag (from Finder, say) shows up as a new
        // drag pasteboard; then the panel stays for the drop.
        if closeOnRelease == nil {
            dragCount = NSPasteboard(name: .drag).changeCount
            closeOnRelease = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkRelease() }
            }
        }
        return false
    }

    private func checkRelease() {
        guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
        closeOnRelease?.invalidate()
        closeOnRelease = nil
        let dragged = NSPasteboard(name: .drag).changeCount != dragCount
        guard !dragged, popover.isShown else { return }
        allowClose = true
        popover.performClose(nil)
    }

    /// Points the panel's arrow at the ear. The popover only re-measures when its rect changes, and the
    /// ear's rect (in the button) can be the same while the whole item has moved, so nudge it first.
    private func reanchorPanel() {
        let ear = statusItem.earRect
        popover.positioningRect = ear.offsetBy(dx: 0.5, dy: 0)
        popover.positioningRect = ear
    }

    func popoverDidClose(_ notification: Notification) {
        popover.animates = true
        closeOnRelease?.invalidate()
        closeOnRelease = nil
        statusItem.holdWidth = false
        model.nowPlaying.stopPolling()
        model.panelCloses += 1
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        if let spaceMonitor { NSEvent.removeMonitor(spaceMonitor) }
        spaceMonitor = nil
        controlMonitors.forEach(NSEvent.removeMonitor)
        controlMonitors = []
        pinTimer?.invalidate()
        pinTimer = nil
        model.panelPinned = false
        heldKeys.reset()
    }

    /// Swaps the popover's own glass (which also draws the arrow) for a darker material,
    /// so arrow and body stay one surface.
    private func darkenPopoverGlass() {
        guard let content = popover.contentViewController?.view.window?.contentView else { return }
        var root = content
        while let parent = root.superview { root = parent }
        func effectViews(in view: NSView) -> [NSVisualEffectView] {
            (view as? NSVisualEffectView).map { [$0] } ?? view.subviews.flatMap(effectViews)
        }
        let glass = effectViews(in: root)
        for effect in glass {
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
        }
        log.debug("Popover glass views darkened: \(glass.count) in \(String(describing: type(of: root)), privacy: .public)")
    }

    // MARK: Status item

    private func updateStatusItem() {
        statusItem?.reserveLevel = model.showLevelInMenuBar
        if model.captureState == .needsPermission {
            statusItem?.update(text: "!", color: .systemOrange)
        } else if model.showLevelInMenuBar, let spl = model.liveSPL {
            statusItem?.update(text: String(format: "%.0f", spl), color: Theme.levelNSColor(spl))
        } else {
            // Sound on but a quiet second: keep the box. Muted or nothing playing: back to the ear.
            let keep = model.showLevelInMenuBar && model.captureState == .running && !model.volume.isSilent
            statusItem?.update(text: nil, color: .secondaryLabelColor, keepBox: keep)
        }
    }

    /// Hidden for a menu bar app, but keeps ⌘Q and copy/paste working in text fields.
    static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        submenu("Decibel", [NSMenuItem(title: "Quit Decibel", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        submenu("Edit", [
            NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"),
            NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
        ])
        return main
    }
}

/// `--gamehub`: prints the box's state and every report it sends (turn the wheel to see `07 25 nn`).
@MainActor
enum GameHubProbe {
    private static let hub = GameHub()

    static func run(seconds: Double) {
        setvbuf(stdout, nil, _IOLBF, 0)
        hub.sendsLevel = false
        var last = hub.state
        hub.onChange = {
            if hub.state != last { print("state: \(hub.state)"); last = hub.state }
        }
        hub.onReport = { bytes in
            let hex = bytes.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
            print("report: \(hex)  → \(GameHub.parse(bytes))")
        }
        hub.start()
        print("ArctisVolum running: \(GameHub.arctisVolumRunning())")
        print("Remembered level: \(hub.attenuation.map { "−\($0) dB" } ?? "none")")
        print("Listening for \(Int(seconds)) s…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if hub.state == .absent { print("No GameHub found (USB 1038:2290, usage page FFC0).") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            print("final state: \(hub.state)")
            exit(0)
        }
    }
}

