import SwiftUI
import AppKit
import Carbon.HIToolbox

/// Everything that used to live in the gear menu, plus the accent colour.
struct SettingsPage: View {
    @Environment(AppModel.self) private var model
    /// The sync window over the page: after turning sync on, or from the row's arrow.
    @State private var showSync = CommandLine.arguments.contains("--snapshot") && CommandLine.arguments.contains("sync")

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings")
            Divider()
            VStack(spacing: 8) {
                section("Appearance") {
                    AccentPicker()
                    Divider()
                    SafeColorRow()
                }

                section("General") {
                    toggleRow("Launch at login",
                              isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    Divider()
                    toggleRow("Show level in menu bar",
                              isOn: Binding(get: { model.showLevelInMenuBar }, set: { model.showLevelInMenuBar = $0 }))
                    Divider()
                    // Through a Decibel folder in iCloud Drive: listening, settings, devices and measurements.
                    row("Sync with Other Macs") {
                        HStack(spacing: 10) {
                            if model.syncEnabled {
                                SyncOpenButton { withAnimation(.smooth(duration: 0.3)) { showSync = true } }
                                    .transition(.opacity)
                            }
                            Toggle(L("Sync with Other Macs"), isOn: Binding(get: { model.syncEnabled }, set: { on in
                                if !on && !confirmSyncOff() { return }
                                withAnimation(.smooth(duration: 0.3)) {
                                    model.syncEnabled = on
                                    showSync = on   // on: what's next comes up at once
                                }
                            }))
                            .labelsHidden().toggleStyle(PanelSwitchStyle())
                        }
                    }
                    Divider()
                    row("Listening history") {
                        OutlineButton(title: L("Reset"), destructive: true) { confirmReset() }
                    }
                }

                // What the panel speaks and plays.
                section("Preferences") {
                    row("Language") { LanguagePicker() }
                    Divider()
                    // What a click on "Not playing" opens.
                    row("Music app") { MusicAppPicker() }
                }

                // The keys that open the panel and keep it open.
                section("Controls") {
                    row("Press to open") {
                        ShortcutField(combo: model.controlTwice ? model.openCombo : nil, tapped: true) { combo in
                            if let combo { model.openCombo = combo }
                            model.controlTwice = combo != nil
                        }
                    }
                    if model.controlTwiceNeedsAccess {
                        row("Needs Accessibility access") {
                            Button("Allow") { VolumeKeys.openAccessibilitySettings() }.buttonStyle(.pill(.prominent))
                        }
                    }
                    Divider()
                    row("Hold to keep open") {
                        ShortcutField(combo: model.pinCombo, tapped: false) { model.pinCombo = $0 }
                    }
                }

                // Three equal buttons. The version and what a check found sit in the footer, as on the
                // other pages. (⌘Q quits, from the app's menu.)
                Card {
                    HStack(spacing: 8) {
                        UpdateButton()
                        actionButton("Share") { ShareDecibel.showMenu(below: shareFrame) }
                            .background(GeometryReader { g in
                                Color.clear.onAppear { shareFrame = g.frame(in: .named(PanelRoot.space)) }
                                    .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in shareFrame = f }
                            })
                        actionButton("Uninstall", destructive: true) { Uninstaller.confirmAndUninstall(model: model) }
                    }
                }
            }
            .padding(12)
        }
        .overlay {
            if showSync {
                SyncSheet { withAnimation(.smooth(duration: 0.3)) { showSync = false } }
                    .transition(.opacity)
            }
        }
    }


    /// Off starts everything over (see AppModel.forgetSync), so it asks once something is syncing.
    private func confirmSyncOff() -> Bool {
        guard model.syncSetUp || !model.linkedMacs.isEmpty else { return true }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Turn off sync?")
        alert.informativeText = L("The other Macs’ listening leaves this Mac, and Macs paired with a code are forgotten. Turning it on again starts over.")
        alert.addButton(withTitle: L("Turn Off"))
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Hearing's charts, Average and the dose start over. Measurements, devices and settings stay.
    private func confirmReset() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Reset listening history?")
        alert.informativeText = model.syncEnabled
            ? L("Average, the charts and the dose start over on all your Macs. Measurements, devices and settings stay.")
            : L("Average, the charts and the dose start over. Measurements, devices and settings stay.")
        alert.addButton(withTitle: L("Reset")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        withAnimation(.smooth(duration: 0.3)) { model.resetAllListening() }
    }

    // MARK: Building blocks

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        SectionCard(title: title) { content() }
    }

    /// Where the Share button is (window coordinates, from the top), so its menu opens under it.
    @State private var shareFrame: CGRect = .zero

    /// Every button in Settings has this width, so they line up.
    static let buttonWidth: CGFloat = 100


    private func row(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack {
            Text(L(title)).font(.system(size: 13))
            Spacer()
            trailing()
        }
        .frame(minHeight: 30)
    }

    /// Equal shares of the row.
    private func actionButton(_ title: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(L(title), role: destructive ? .destructive : nil, action: action)
            .buttonStyle(.pill(destructive ? .destructive : .normal, wide: true))
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        row(title) {
            Toggle(L(title), isOn: isOn).labelsHidden()
                .toggleStyle(PanelSwitchStyle())   // only the switches take the accent; buttons and menus stay neutral
        }
    }
}

/// The colour of levels under 80 dB, picked like the accent: plain green, or the rainbow dot, which opens
/// a colour wheel under it (its reset puts the knob in the white middle).
private struct SafeColorRow: View {
    @Environment(AppModel.self) private var model
    @State private var appearance = Appearance.shared
    @State private var hovered: Int?
    /// Like the accent's: open on a click on the rainbow, folded each time the panel closes.
    @State private var wheelOpen = false

    private var custom: Bool { appearance.safeHue != nil }

    var body: some View {
        VStack(spacing: 8) {
            // The two dots right under the accent row's last two, laid out the same way (eight slots).
            ZStack(alignment: .leading) {
                Text("Color under 80 dB").font(.system(size: 13))
                HStack(spacing: 0) {
                    ForEach(0..<AccentChoice.allCases.count, id: \.self) { i in
                        if i > 0 { Spacer(minLength: 0) }
                        let slot = i - (AccentChoice.allCases.count - 2)
                        if slot < 0 {
                            Color.clear.frame(width: 26, height: 26)
                        } else {
                            dot(slot)
                        }
                    }
                }
                .padding(.horizontal, -3)
            }
            .frame(minHeight: 26)
            if custom && wheelOpen {
                ColorWheel(hue: Binding(get: { appearance.safeHue ?? appearance.safePickHue },
                                        set: { appearance.safeHue = $0; appearance.safePickHue = $0 }),
                           saturation: $appearance.safeSaturation)
                    .frame(width: 132, height: 132)
                    .frame(maxWidth: .infinity)
                    // Like the accent wheel's: under the rainbow dot, as big as it; the knob back to white.
                    .overlay(alignment: .topTrailing) {
                        Button {
                            withAnimation(.smooth(duration: 0.25)) { appearance.safeSaturation = 0 }
                        } label: {
                            Image(systemName: "arrow.counterclockwise").font(.system(size: 19, weight: .semibold))
                                .frame(width: 20, height: 20)
                                .contentShape(Circle())
                        }
                        .buttonStyle(IconButton())
                        .accessibilityLabel("Reset color under 80 dB")
                    }
                    .padding(.bottom, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            }
        }
        .onChange(of: model.panelCloses) { wheelOpen = false }
    }

    /// 0: plain green. 1: the rainbow, for a colour of your own. Picked: a check and a ring in its colour.
    private func dot(_ slot: Int) -> some View {
        let selected = (slot == 1) == custom
        let ring: Color = slot == 0 ? .green : appearance.safeColor
        return Group {
            if slot == 0 {
                Circle().fill(Color.green)
            } else {
                Circle().fill(AngularGradient(colors: ColorWheel.hues, center: .center))
            }
        }
        .frame(width: 20, height: 20)
        .overlay {
            if selected {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(slot == 0 ? Theme.on(.green) : Color.white)
            }
        }
        .padding(3)
        .overlay(Circle().strokeBorder(selected ? ring : .white.opacity(hovered == slot ? 0.85 : 0),
                                       lineWidth: selected ? 2 : 1.5))
        .animation(.smooth(duration: 0.3), value: hovered)
        .contentShape(Circle())
        .onHover { inside in
            if inside { hovered = slot } else if hovered == slot { hovered = nil }
        }
        .onTapGesture {
            withAnimation(.smooth(duration: 0.25)) {
                if slot == 1 { wheelOpen = custom ? !wheelOpen : true }
                appearance.safeHue = slot == 0 ? nil : (appearance.safeHue ?? appearance.safePickHue)
            }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(slot == 0 ? "Green" : "Custom")
    }
}

/// A row of colour dots, the last one a rainbow that opens a colour wheel; the panel recolours as you pick.
private struct AccentPicker: View {
    @Environment(AppModel.self) private var model
    @State private var appearance = Appearance.shared
    @State private var hovered: AccentChoice?
    /// The wheel shows once the rainbow is clicked (again to fold it), and is folded each time the panel closes.
    @State private var wheelOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Accent color").font(.system(size: 13))
            // First under the A of "Accent", last at the right edge, evenly spread between (the rings stick
            // out 3 pt either side, like the swatches' own padding).
            HStack(spacing: 0) {
                ForEach(Array(AccentChoice.allCases.enumerated()), id: \.element) { i, choice in
                    if i > 0 { Spacer(minLength: 0) }
                    let selected = appearance.accent == choice
                    swatch(choice)
                        .frame(width: 20, height: 20)
                        .overlay {
                            if selected {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(choice == .custom ? Color.white : Theme.onAccent)
                            }
                        }
                        .padding(3)
                        // Picked: a ring in its colour. Under the pointer: a thin white ring fades in.
                        .overlay(Circle().strokeBorder(selected ? choice.color : .white.opacity(hovered == choice ? 0.85 : 0),
                                                       lineWidth: selected ? 2 : 1.5))
                        .animation(.smooth(duration: 0.3), value: hovered)
                        .contentShape(Circle())
                        .onHover { inside in
                            if inside { hovered = choice } else if hovered == choice { hovered = nil }
                        }
                        .onTapGesture {
                            withAnimation(.smooth(duration: 0.25)) {
                                if choice == .custom { wheelOpen = appearance.accent == .custom ? !wheelOpen : true }
                                appearance.accent = choice
                            }
                        }
                }
            }
            .padding(.horizontal, -3)
            if appearance.accent == .custom && wheelOpen {
                ColorWheel(hue: $appearance.customHue, saturation: $appearance.customSaturation)
                    .frame(width: 132, height: 132)
                    .frame(maxWidth: .infinity)
                    // Top right, under the rainbow dot: the knob back to the middle, white.
                    .overlay(alignment: .topTrailing) {
                        Button {
                            withAnimation(.smooth(duration: 0.25)) { appearance.customSaturation = 0 }
                        } label: {
                            // As big as the swatches, and right under the last one (its centre 10 pt in).
                            Image(systemName: "arrow.counterclockwise").font(.system(size: 19, weight: .semibold))
                                .frame(width: 20, height: 20)
                                .contentShape(Circle())
                        }
                        .buttonStyle(IconButton())
                        .accessibilityLabel("Reset accent color")
                    }
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            }
        }
        .onChange(of: model.panelCloses) { wheelOpen = false }
    }

    @ViewBuilder
    private func swatch(_ choice: AccentChoice) -> some View {
        if choice == .custom {
            Circle().fill(AngularGradient(colors: ColorWheel.hues, center: .center))
        } else {
            Circle().fill(choice.color)   // flat, no lit-from-above gradient
        }
    }
}

/// Hue around the circle, saturation from the centre (white) to the edge. Drag or click to pick.
struct ColorWheel: View {
    @Binding var hue: Double
    @Binding var saturation: Double

    static let hues: [Color] = stride(from: 0.0, through: 1.0, by: 1.0 / 12).map { Color(hue: $0, saturation: 1, brightness: 0.96) }

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let radius = size / 2
            let centre = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            // Hue 0 at the right, increasing counter-clockwise, matching AngularGradient's layout.
            let angle = hue * 2 * .pi
            let knob = CGPoint(x: centre.x + cos(angle) * radius * saturation,
                               y: centre.y + sin(angle) * radius * saturation)
            ZStack {
                Circle().fill(AngularGradient(colors: Self.hues, center: .center))
                Circle().fill(RadialGradient(colors: [.white, .white.opacity(0)], center: .center,
                                             startRadius: 0, endRadius: radius))
                Circle().strokeBorder(.white.opacity(0.15), lineWidth: 1)
                Circle()
                    .fill(Color(hue: hue, saturation: saturation, brightness: Appearance.wheelBrightness(saturation, full: 0.96)))
                    .frame(width: 16, height: 16)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .position(knob)
            }
            .frame(width: size, height: size)
            .position(centre)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let dx = g.location.x - centre.x, dy = g.location.y - centre.y
                var a = atan2(dy, dx) / (2 * .pi)
                if a < 0 { a += 1 }
                hue = a
                saturation = min(1, max(0.15, sqrt(dx * dx + dy * dy) / radius))
            })
        }
    }
}

/// "Update" checks (the footer says what it found); with a newer version there, it turns blue and installs.
private struct UpdateButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let updater = model.updater
        switch updater.state {
        case .available:
            // Found one: the same button turns blue and installs it.
            Button("Install") { Task { await updater.install(beforeQuit: { model.flush() }) } }
                .buttonStyle(.pill(.prominent, wide: true))
        case .checking, .installing:
            Button {} label: { ProgressView().controlSize(.small) }
                .buttonStyle(.pill(.normal, wide: true))
                .disabled(true)
        case .idle, .upToDate, .failed:
            Button("Update") { Task { await updater.check() } }
                .buttonStyle(.pill(.normal, wide: true))
        }
    }
}

/// A shortcut in a box: its keys' symbols (⌃⌃ for Control twice, ⌥A). A click listens, outlined in the
/// accent: press any one or two keys (holding the first while finding the second); for opening, tap it
/// a few times for that many taps. It's saved as soon as it's played and the outline goes (click again
/// to change it). Delete on its own turns it off; Escape on its own leaves it as it was.
private struct ShortcutField: View {
    @Environment(AppModel.self) private var model
    let combo: KeyCombo?
    /// Opening counts taps; pinning is one held press.
    let tapped: Bool
    let set: (KeyCombo?) -> Void

    @State private var recording = false
    @State private var hoveringField = false
    @State private var monitors: [Any] = []
    @State private var keys = HeldKeys()
    @State private var labels: [UInt16: String] = [:]
    /// What it shows while listening: the last thing played (or what's being pressed now).
    @State private var pending: KeyCombo?
    @State private var lastChord = Date.distantPast
    @State private var settle: DispatchWorkItem?
    /// When a click ended listening: the same click's release mustn't start it again.
    @State private var clickedOff = Date.distantPast

    var body: some View {
        let shown = recording ? pending : combo
        Button {
            if recording { stop() } else if Date().timeIntervalSince(clickedOff) > 0.6 { start() }
        } label: {
            // Just the keys, in a box the size of the switches above (wider only if they need it).
            Group {
                if let shown { Text(shown.display).font(.system(size: 12, weight: .semibold)).tracking(1) }
                else { Text("Off").font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .fixedSize()
            .contentTransition(.numericText())
            .padding(.horizontal, 8)
            .frame(minWidth: 44, minHeight: 22)
            // Like the −14 LUFS button: a light grey outline, no fill (white under the pointer), the
            // accent while listening.
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(recording ? AnyShapeStyle(Theme.accent)
                                  : AnyShapeStyle(Color.primary.opacity(hoveringField ? 1 : 0.25)),
                                  lineWidth: 1.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onHover { hoveringField = $0 }
            .animation(.smooth(duration: 0.3), value: hoveringField)
        }
        .buttonStyle(.plain)
        .animation(.smooth(duration: 0.2), value: recording)
        .animation(.snappy, value: shown)
        .onDisappear { stop() }
    }

    private func start() {
        guard !model.isSnapshot else { return }
        pending = combo
        keys.reset()
        labels = [:]
        lastChord = .distantPast
        lastPlayed = []
        pendingTaps = nil
        recording = true
        model.recordingShortcut = true
        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp, .leftMouseDown]) { event in
                MainActor.assumeIsolated { handle(event) }
            },
        ].compactMap { $0 }
    }

    private func stop() {
        settle?.cancel(); settle = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        recording = false
        model.recordingShortcut = false
    }

    private func save(_ new: KeyCombo?) {
        if new != combo { set(new) }
        stop()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        if event.type == .leftMouseDown {
            clickedOff = Date()
            stop()   // a click elsewhere (or on the box) leaves it as it was
            return event
        }
        let code = event.keyCode
        // Escape or Delete on their own: leave it, or turn it off.
        if event.type == .keyDown, keys.held.isEmpty, !event.isARepeat {
            if code == UInt16(kVK_Escape) { stop(); return nil }
            if code == UInt16(kVK_Delete) || code == UInt16(kVK_ForwardDelete) { save(nil); return nil }
        }
        let flag = KeyCombo.modifierFlag(code)
        // A third key is ignored: two at most.
        if keys.held.count >= KeyCombo.maxKeys, !keys.held.contains(KeyCombo.normalized(code)),
           flag.map({ event.modifierFlags.contains($0) }) ?? (event.type == .keyDown) {
            return nil
        }
        if event.type == .keyDown, flag == nil { labels[KeyCombo.normalized(code)] = KeyCombo.label(of: event) }
        let change = keys.feed(code: code, isModifier: flag != nil,
                               flagSet: flag.map { event.modifierFlags.contains($0) } ?? false,
                               keyDown: event.type == .keyDown, at: event.timestamp)
        switch change {
        case .none:
            break
        case .down:
            settle?.cancel()
            pending = chord(taps: 1)   // shows what's down so far
        case .up:
            guard keys.held.isEmpty else { break }
            var played = chord(taps: 1)
            if !tapped { save(played); break }
            // The same chord again quickly: one more tap.
            let again = Date().timeIntervalSince(lastChord) <= DoubleControl.maxGap + 0.15
                && lastPlayed == played.codes
            played.taps = again ? min((pendingTaps ?? 1) + 1, 4) : 1
            pendingTaps = played.taps
            lastPlayed = played.codes
            lastChord = Date()
            pending = played
            settle?.cancel()
            let work = DispatchWorkItem { if recording { save(Self.usable(played)) } }
            settle = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (played.taps == 4 ? 0.2 : DoubleControl.maxGap + 0.15),
                                          execute: work)
        }
        return nil
    }

    @State private var pendingTaps: Int?
    @State private var lastPlayed: Set<UInt16> = []

    private func chord(taps: Int) -> KeyCombo {
        KeyCombo(keys: keys.chord.map { KeyCombo.Key(code: $0, label: labels[$0] ?? "") }, taps: taps)
    }

    /// A lone modifier or letter pressed once would fire all the time (every ⌃, every A): it opens on two
    /// taps at least. Function keys and combos are fine once.
    private static func usable(_ combo: KeyCombo) -> KeyCombo {
        var combo = combo
        if combo.keys.count == 1, let key = combo.keys.first,
           KeyCombo.isModifier(key.code) || KeyCombo.symbol(for: key) == key.label {
            combo.taps = max(2, combo.taps)
        }
        return combo
    }
}

/// English or Norsk (shown as 🇺🇸 and 🇳🇴), as a menu like the others. Picking the other one restarts Decibel in it.
/// The way back into the sync window: an arrow, white under the pointer.
private struct SyncOpenButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.smooth(duration: 0.3), value: hovering)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("Sync"))
    }
}

/// A word in a thin box, the size of the shortcut and language boxes: white outline under the pointer.
private struct OutlineButton: View {
    let title: String
    var destructive = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(destructive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.primary))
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

/// The app a click on "Not playing" opens, shown as its icon in a box like the language's flag.
private struct MusicAppPicker: View {
    @Environment(AppModel.self) private var model
    @State private var frame: CGRect = .zero
    @State private var hovering = false
    @State private var open = false

    var body: some View {
        Button {
            open = true
            DispatchQueue.main.async {
                show()
                open = false
            }
        } label: {
            Group {
                if let icon = MusicApp.monoIcon(model.musicApp) {
                    Image(nsImage: icon).resizable().frame(width: 15, height: 15).foregroundStyle(.primary)
                } else {
                    Image(systemName: "music.note").font(.system(size: 12, weight: .semibold))
                }
            }
            .frame(width: 44, height: 22)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(open ? AnyShapeStyle(Theme.accent)
                                  : AnyShapeStyle(Color.primary.opacity(hovering ? 1 : 0.25)), lineWidth: 1.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onHover { hovering = $0 }
            .animation(.smooth(duration: 0.3), value: hovering)
            .animation(.smooth(duration: 0.2), value: open)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .accessibilityLabel(L("Music app"))
        .accessibilityValue(MusicApp.name(model.musicApp))
    }

    /// The music apps on this Mac, the picked one ticked (also when it came from Other…), and Other….
    private func show() {
        let menu = NSMenu()
        var ids = MusicApp.known.filter { MusicApp.url($0) != nil }
        if !ids.contains(model.musicApp) { ids.append(model.musicApp) }
        for id in ids {
            let item = ClosureMenuItem(MusicApp.name(id)) { model.musicApp = id }
            item.image = MusicApp.icon(id, size: 16)
            item.state = model.musicApp == id ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(L("Other…")) { pickOther() })
        PanelMenu.popUp(menu, below: frame, trailing: true)
    }

    private func pickOther() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
        model.musicApp = id
    }
}

private struct LanguagePicker: View {
    @Environment(AppModel.self) private var model
    @State private var frame: CGRect = .zero
    @State private var hovering = false
    /// While its menu is open: outlined in the accent, like a shortcut box listening.
    @State private var open = false

    /// Each language as its flag (the names stay for VoiceOver).
    private static let choices = [("en", "🇺🇸", "English"), ("nb", "🇳🇴", "Norsk")]

    var body: some View {
        // Just the flag, in a box the size of the shortcut boxes and switches above it.
        Button {
            open = true
            // The menu holds the run loop while it's open: draw the accent outline first, then show it.
            DispatchQueue.main.async {
                show()
                open = false
            }
        } label: {
            Text(Self.choices.first { $0.0 == model.language }?.1 ?? "🇺🇸")
                .font(.system(size: 13))
                .frame(width: 44, height: 22)
                .background {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(open ? AnyShapeStyle(Theme.accent)
                                      : AnyShapeStyle(Color.primary.opacity(hovering ? 1 : 0.25)), lineWidth: 1.5)
                }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
                .animation(.smooth(duration: 0.3), value: hovering)
                .animation(.smooth(duration: 0.2), value: open)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .accessibilityLabel(L("Language"))
        .accessibilityValue(Self.choices.first { $0.0 == model.language }?.2 ?? "English")
    }

    private func show() {
        let menu = NSMenu()
        for (code, flag, name) in Self.choices {
            let item = ClosureMenuItem(flag) { model.setLanguage(code) }
            item.setAccessibilityLabel(name)
            item.state = model.language == code ? .on : .off
            menu.addItem(item)
        }
        PanelMenu.popUp(menu, below: frame, width: frame.width, trailing: true)
    }
}
