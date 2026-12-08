import SwiftUI

/// Everything that used to live in the gear menu, plus the accent colour.
struct SettingsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings")
            Divider()
            VStack(spacing: 8) {
                section("General") {
                    toggleRow("Launch at login",
                              isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    Divider()
                    toggleRow("Show level in menu bar",
                              isOn: Binding(get: { model.showLevelInMenuBar }, set: { model.showLevelInMenuBar = $0 }))
                    Divider()
                    row("Press to open") {
                        ShortcutField(key: model.controlTwice ? model.openKey : nil, presses: model.openPresses) { key, n in
                            if let key { model.openKey = key; model.openPresses = n }
                            model.controlTwice = key != nil
                        }
                    }
                    if model.controlTwiceNeedsAccess {
                        row("Needs Accessibility access") {
                            Button("Allow") { VolumeKeys.openAccessibilitySettings() }.buttonStyle(.pill(.prominent))
                        }
                    }
                    Divider()
                    row("Hold to keep open") {
                        ShortcutField(key: model.pinKey) { key, _ in model.pinKey = key }
                    }
                    Divider()
                    row("Language") { LanguagePicker() }
                }

                section("Appearance") {
                    AccentPicker()
                    Divider()
                    SafeColorRow()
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
            Toggle(L(title), isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .tint(Theme.accent)   // only the switches take the accent; buttons and menus stay neutral
        }
    }
}

/// The colour of levels under 80 dB: a dot in that colour opens the colour wheel under it; reset (shown
/// once it's been changed) brings back plain green.
private struct SafeColorRow: View {
    @State private var appearance = Appearance.shared
    @State private var open = false
    @State private var hovered = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Color under 80 dB").font(.system(size: 13))
                Spacer()
                if appearance.safeHue != nil {
                    Button {
                        withAnimation(.smooth(duration: 0.25)) { appearance.safeHue = nil }
                    } label: {
                        Image(systemName: "arrow.counterclockwise").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset to green")
                    .transition(.opacity)
                }
                Circle().fill(appearance.safeColor)
                    .frame(width: 20, height: 20)
                    .padding(3)
                    .overlay(Circle().strokeBorder(open ? appearance.safeColor : .white.opacity(hovered ? 0.85 : 0),
                                                   lineWidth: open ? 2 : 1.5))
                    .contentShape(Circle())
                    .onHover { hovered = $0 }
                    .onTapGesture { withAnimation(.smooth(duration: 0.25)) { open.toggle() } }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Color under 80 dB")
                    // Right under the rainbow dot above, which ends at the row's edge.
                    .padding(.trailing, -3)
            }
            .frame(minHeight: 26)
            .animation(.easeOut(duration: 0.15), value: hovered)
            if open {
                ColorWheel(hue: Binding(get: { appearance.safeHue ?? Appearance.greenHue },
                                        set: { appearance.safeHue = $0 }),
                           saturation: $appearance.safeSaturation)
                    .frame(width: 132, height: 132)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            }
        }
    }
}

/// A row of colour dots, the last one a rainbow that opens a colour wheel; the panel recolours as you pick.
private struct AccentPicker: View {
    @State private var appearance = Appearance.shared
    @State private var hovered: AccentChoice?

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
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                    .shadow(radius: 1)
                            }
                        }
                        .padding(3)
                        // Picked: a ring in its colour. Under the pointer: a thin white ring fades in.
                        .overlay(Circle().strokeBorder(selected ? choice.color : .white.opacity(hovered == choice ? 0.85 : 0),
                                                       lineWidth: selected ? 2 : 1.5))
                        .animation(.easeOut(duration: 0.15), value: hovered)
                        .contentShape(Circle())
                        .onHover { inside in
                            if inside { hovered = choice } else if hovered == choice { hovered = nil }
                        }
                        .onTapGesture { withAnimation(.smooth(duration: 0.25)) { appearance.accent = choice } }
                }
            }
            .padding(.horizontal, -3)
            if appearance.accent == .custom {
                ColorWheel(hue: $appearance.customHue, saturation: $appearance.customSaturation)
                    .frame(width: 132, height: 132)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            }
        }
    }

    @ViewBuilder
    private func swatch(_ choice: AccentChoice) -> some View {
        if choice == .custom {
            Circle().fill(AngularGradient(colors: ColorWheel.hues, center: .center))
        } else {
            Circle().fill(choice.color.gradient)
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
                    .fill(Color(hue: hue, saturation: saturation, brightness: 0.96))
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

/// A shortcut in a pill: the key's symbol, once per tap (⌃⌃ for twice). A click
/// listens, outlined in the accent: the pill keeps showing the key, and changes as you press another (for
/// opening, tap it two to four times; Delete for off). Once picked it's saved and stops listening (click
/// again to change it); Escape leaves it as it was.
private struct ShortcutField: View {
    @Environment(AppModel.self) private var model
    let key: PinKey?
    /// How many taps open; nil for a key that's held.
    var presses: Int? = nil
    let set: (PinKey?, Int) -> Void

    @State private var recording = false
    @State private var hoveringField = false
    @State private var monitors: [Any] = []
    @State private var down: PinKey?
    /// What it will save, while listening: the key (nil for off) and its taps.
    @State private var pending: PinKey?
    @State private var pendingTaps = 2
    @State private var lastTap = Date.distantPast
    @State private var tapRun = 0
    @State private var settle: DispatchWorkItem?
    /// When a click ended listening: the same click's release mustn't start it again.
    @State private var clickedOff = Date.distantPast

    private var tapped: Bool { presses != nil }

    var body: some View {
        let shown = recording ? pending : key
        let count = recording ? pendingTaps : (presses ?? 0)
        Button {
            if recording { save() } else if Date().timeIntervalSince(clickedOff) > 0.6 { start() }
        } label: {
            // Just the key, in a box the size of the switches above.
            Group {
                if let shown { keys(shown, count) } else { Text("Off").foregroundStyle(.secondary) }
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .frame(width: 44, height: 22)   // the switches' size, so the column lines up
            // Like the −14 LUFS button: a light grey outline, no fill (brighter under the pointer), the
            // accent while listening.
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(recording ? AnyShapeStyle(Theme.accent)
                                  : AnyShapeStyle(Color.primary.opacity(hoveringField ? 0.4 : 0.25)),
                                  lineWidth: 1.5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onHover { hoveringField = $0 }
            .animation(.easeOut(duration: 0.12), value: hoveringField)
        }
        .buttonStyle(.plain)
        .help(key.map { tapped ? L("%@ %d times", $0.title, presses ?? 2) : $0.title } ?? "")
        .animation(.smooth(duration: 0.2), value: recording)
        .animation(.smooth(duration: 0.2), value: shown)
        .animation(.snappy, value: count)
        .onDisappear { if recording { save() } }
    }

    /// ⌃, or ⌃⌃ for two taps.
    private func keys(_ key: PinKey, _ count: Int) -> some View {
        // Once per tap: ⌃⌃ for twice.
        Text(String(repeating: key.symbol, count: tapped ? max(1, count) : 1))
            .font(.system(size: 12, weight: .semibold))
            .tracking(1)
            .contentTransition(.numericText())
    }

    private func start() {
        guard !model.isSnapshot else { return }
        pending = key
        pendingTaps = presses ?? 2
        down = nil
        tapRun = 0
        recording = true
        model.recordingShortcut = true
        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown]) { event in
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

    private func save() {
        if pending != key || (tapped && pendingTaps != presses) { set(pending, pendingTaps) }
        stop()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyDown:
            switch event.keyCode {
            case 53: stop()                          // Escape: as it was
            case 36, 76: save()                      // Return
            case 51, 117: pending = nil; save()      // Delete: off
            default: break
            }
            return nil                               // no beep, nothing typed
        case .leftMouseDown:
            clickedOff = Date()
            save()   // a click elsewhere (or on the pill) keeps what was pressed
            return event
        default:
            let mods = event.modifierFlags.intersection([.control, .option, .command, .shift])
            if let key = PinKey.allCases.first(where: { $0.flag == mods }) {
                down = key
                if !tapped { pending = key; save() }   // a held key: picked as soon as it's pressed
            } else if mods.isEmpty, let key = down {
                down = nil
                guard tapped else { return nil }
                // Taps this close together count up; after a pause (or another key) it starts again.
                let quick = Date().timeIntervalSince(lastTap) <= DoubleControl.maxGap && pending == key
                tapRun = quick ? min(tapRun + 1, 4) : 1
                lastTap = Date()
                pending = key
                pendingTaps = max(2, tapRun)
                // Done once the taps stop (or at four): saved, and the outline goes.
                settle?.cancel()
                let work = DispatchWorkItem { if recording { save() } }
                settle = work
                DispatchQueue.main.asyncAfter(deadline: .now() + (tapRun == 4 ? 0.2 : DoubleControl.maxGap + 0.1), execute: work)
            } else {
                down = nil
            }
            return nil
        }
    }
}

/// English or Norsk (shown as 🇺🇸 and 🇳🇴), as a menu like the others. Picking the other one restarts Decibel in it.
private struct LanguagePicker: View {
    @Environment(AppModel.self) private var model
    @State private var frame: CGRect = .zero
    @State private var hovering = false

    /// Each language as its flag (the names stay for VoiceOver).
    private static let choices = [("en", "🇺🇸", "English"), ("nb", "🇳🇴", "Norsk")]

    var body: some View {
        // Just the flag, in a box the size of the shortcut boxes and switches above it.
        Button { show() } label: {
            Text(Self.choices.first { $0.0 == model.language }?.1 ?? "🇺🇸")
                .font(.system(size: 13))
                .frame(width: 44, height: 22)
                .background {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(hovering ? 0.4 : 0.25), lineWidth: 1.5)
                }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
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
