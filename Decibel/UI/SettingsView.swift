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

/// English or Norsk, as a menu like the others. Picking the other one restarts Decibel in it.
/// A shortcut in a pill: the key's symbol (with how many taps above it, like a power: ⌃²). A click
/// listens for a new one: press a modifier key, or for taps, tap it two to four times; Delete turns it
/// off; Escape or a click elsewhere leaves it as it was.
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
    @State private var heard: PinKey?
    @State private var taps = 0
    @State private var settle: DispatchWorkItem?
    /// When a click ended listening: the same click's release mustn't start it again.
    @State private var clickedOff = Date.distantPast

    private var tapped: Bool { presses != nil }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if recording { stop() } else if Date().timeIntervalSince(clickedOff) > 0.6 { start() }
            } label: {
                // As small as the switches: just the key in a snug capsule.
                HStack(spacing: 0) {
                    Group {
                        if recording {
                            if let heard {
                                keys(heard, taps)
                            } else {
                                Text(tapped ? "Tap a key" : "Press a key").foregroundStyle(.secondary)
                            }
                        } else if let key {
                            keys(key, presses ?? 0)
                        } else {
                            Text("Off").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.system(size: 12))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(minWidth: 32, minHeight: 20)
                .background(Capsule().fill(Color.primary.opacity(hoveringField || recording ? 0.14 : 0.09)))
                .contentShape(Capsule())
                .overlay(Capsule().strokeBorder(Theme.accent, lineWidth: 1.5).opacity(recording ? 1 : 0))
                .onHover { hoveringField = $0 }
                .animation(.easeOut(duration: 0.12), value: hoveringField)
            }
            .buttonStyle(.plain)
            .help(key.map { tapped ? L("%@ %d times", $0.title, presses ?? 2) : $0.title } ?? "")

        }
        .animation(.smooth(duration: 0.2), value: recording)
        .animation(.smooth(duration: 0.2), value: key)
        .animation(.snappy, value: taps)
        .onDisappear { stop() }
    }

    /// ⌃, with the number of taps raised beside it.
    private func keys(_ key: PinKey, _ count: Int) -> some View {
        HStack(alignment: .top, spacing: 1) {
            Text(key.symbol).font(.system(size: 12, weight: .semibold))
            if tapped && count > 0 {
                Text("\(count)")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .contentTransition(.numericText())
                    .offset(y: -1)
            }
        }
    }

    private func start() {
        guard !model.isSnapshot else { return }
        recording = true
        model.recordingShortcut = true
        down = nil; heard = nil; taps = 0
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

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyDown:
            if event.keyCode == 53 { stop() }   // Escape
            if event.keyCode == 51 || event.keyCode == 117 { finishOff() }   // Delete turns it off
            return nil                          // other keys: no beep, nothing typed
        case .leftMouseDown:
            clickedOff = Date()
            stop()   // a click elsewhere (or on the field again) leaves it as it was
            return event
        default:
            let mods = event.modifierFlags.intersection([.control, .option, .command, .shift])
            if let key = PinKey.allCases.first(where: { $0.flag == mods }) {
                down = key
                if !tapped { finish(key, 0) }
            } else if mods.isEmpty, let key = down {
                down = nil
                if heard != key { heard = key; taps = 0 }
                taps = min(taps + 1, 4)
                // Taps keep coming while they're this close together, as when opening.
                settle?.cancel()
                let work = DispatchWorkItem { finish(key, max(2, taps)) }
                settle = work
                DispatchQueue.main.asyncAfter(deadline: .now() + (taps == 4 ? 0.15 : 0.5), execute: work)
            } else {
                down = nil
            }
            return nil
        }
    }

    private func finishOff() {
        set(nil, presses ?? 2)
        stop()
    }

    private func finish(_ key: PinKey, _ count: Int) {
        set(key, count)
        stop()
    }
}

private struct LanguagePicker: View {
    @Environment(AppModel.self) private var model
    @State private var frame: CGRect = .zero

    /// Each language in its own words.
    private static let choices = [("en", "English"), ("nb", "Norsk")]

    var body: some View {
        Button { show() } label: {
            PillLabel(title: Self.choices.first { $0.0 == model.language }?.1 ?? "English")
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .accessibilityLabel(L("Language"))
    }

    private func show() {
        let menu = NSMenu()
        for (code, name) in Self.choices {
            let item = ClosureMenuItem(name) { model.setLanguage(code) }
            item.state = model.language == code ? .on : .off
            menu.addItem(item)
        }
        PanelMenu.popUp(menu, below: frame, width: frame.width, trailing: true)
    }
}
