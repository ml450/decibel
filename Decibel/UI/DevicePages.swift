import SwiftUI
import AppKit

/// Back-button header used by the panel's sub-pages.
struct PageHeader: View {
    @Environment(AppModel.self) private var model
    let title: String

    var body: some View {
        ZStack {
            Text(title).font(.headline)
            HStack {
                // A round button with just the arrow, like macOS's own.
                Button { model.goBack() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(.pill(round: true))
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Back")
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// Changes are saved as they're made (a moment after the wheel stops), so there's no Save button.
struct DeviceEditPage: View {
    @Environment(AppModel.self) private var model
    @State private var profile: DeviceProfile
    @State private var saveTask: Task<Void, Never>?
    @State private var editingName = false
    @State private var nameDraft = ""
    @FocusState private var nameFocused: Bool
    /// A click outside the name field ends the rename: clicking empty space in the panel doesn't take the
    /// focus away from a text field on macOS, so the cursor would otherwise stay.
    @State private var nameHovered = false
    @State private var clickAway = EventWatcher()

    init(profile: DeviceProfile) {
        _profile = State(initialValue: profile)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Device")
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    // The icon is the switch: click it to step through the pictures, headphones to speakers
                    // to displays and Macs; headphones or speakers follows. The Mac's own speakers are what
                    // they are.
                    if builtInSpeakers && profile.kind == .macSpeakers {
                        DeviceIcon(symbol: profile.symbol, size: 34)
                    } else {
                        KindIcon(kind: $profile.kind, uid: profile.uid,
                                 speakers: builtInSpeakers ? .macSpeakers : .externalSpeakers, symbol: profile.symbol)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        name
                        Text("\(profile.kind.label) · \(profile.transport.label)")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .contentTransition(.opacity)
                            .animation(.smooth(duration: 0.2), value: profile.kind)
                    }
                    Spacer(minLength: 8)
                    // What it plays at right now; a device that isn't playing shows nothing here.
                    if model.device?.uid == profile.uid { HeaderLevel() }
                }
                .padding(.bottom, 2)
                // How loud it's been first; the setting behind the numbers below it.
                if model.devicesEverUsed.contains(profile.uid) || model.device?.uid == profile.uid {
                    LevelsCard(summary: model.deviceSummary, device: profile.uid)
                }
                // The box's own EQ, above the offset: what it sounds like before how it's measured.
                if GameHub.isGameHubAudio(name: profile.name, transport: profile.transport),
                   model.gameHub.everSeen || model.gameHub.state != .absent {
                    EqualizerCard()
                }
                Card {
                    // Laid out like Average: heading, the value big under it, then a caption line.
                    VStack(alignment: .leading, spacing: 0) {
                        // Reset sits in the card's top-right corner, level with the heading. An overlay, so
                        // its taller hit area never changes the row's height (and the panel's).
                        Text("Offset").font(Theme.cardHeading).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            // The Ω pill hangs from the card's top padding, as far from the top as from the right.
                            .overlay(alignment: profile.takesImpedance ? .topTrailing : .trailing) {
                                HStack(spacing: 6) {
                                    if !atDefault {
                                        Button {
                                            profile.offset = profile.defaultOffset
                                            profile.calibrated = false
                                        } label: {
                                            Image(systemName: "arrow.counterclockwise").font(.system(size: 17, weight: .semibold))
                                                .frame(width: 28, height: 26)
                                        }
                                        .buttonStyle(IconButton())
                                        .accessibilityLabel("Reset offset")
                                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                                    }
                                    // Wired headphones: their impedance sets the offset, from what the jack gives.
                                    if profile.takesImpedance {
                                        ImpedanceMenu(ohms: profile.impedance) { ohms in
                                            OffsetDefaults.shared.setImpedance(ohms, for: profile.uid)
                                            OffsetDefaults.shared.set(nil, for: profile.uid)
                                            profile.offset = profile.defaultOffset
                                            profile.calibrated = false
                                        }
                                    }
                                }
                                // The reset glyph alone, not its hit area, sits as far from the card's right
                                // edge as from its top.
                                .offset(x: profile.takesImpedance ? 0 : 7)
                            }
                            .animation(.snappy(duration: 0.2), value: atDefault)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(Format.wheelValue(profile.offset))
                                .font(.system(size: 30, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText(value: profile.offset))
                            Text("dB").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        }
                        .animation(.snappy(duration: 0.2), value: profile.offset)
                    }
                    // The volume the estimate uses, like the line under Average.
                    if model.device?.uid == profile.uid {
                        VolumeCaption().padding(.top, -6)
                    }
                    // Turned away from the default, a button over the marker makes this value this
                    // device's default: where the dot sits and reset goes.
                    ValueWheel(value: $profile.offset, range: 40...140, step: 0.5, marker: profile.defaultOffset)
                        .padding(.top, 24)
                        .overlay(alignment: .top) {
                            if !atDefault {
                                Button("Save Offset") {
                                    OffsetDefaults.shared.set(profile.offset == profile.modelDefault ? nil : profile.offset,
                                                              for: profile.uid)
                                    profile.calibrated = false
                                }
                                .buttonStyle(TintedPill())
                                .transition(.opacity)
                            }
                        }
                        .animation(.easeInOut(duration: 0.25), value: atDefault)
                        .padding(.top, -6)
                }
                if GameHub.isGameHubAudio(name: profile.name, transport: profile.transport),
                   model.gameHub.everSeen || model.gameHub.state != .absent {
                    GameHubCard()
                }
            }
            .padding(12)
        }
        .onChange(of: profile.kind) { _, kind in
            if !profile.calibrated { profile.offset = profile.defaultOffset }
        }
        .onChange(of: profile.offset) { _, offset in
            // A hand-tuned value is remembered as such, so new defaults never overwrite it.
            profile.calibrated = offset != profile.defaultOffset
        }
        .onChange(of: profile) { scheduleSave() }
        .onAppear { model.statsDevice = profile.uid }
        .onDisappear {
            if editingName { commitName() }
            save()
            if model.statsDevice == profile.uid { model.statsDevice = nil }
        }
    }

    /// Double-click the name to rename it (here in Decibel; Return keeps it, Esc cancels, empty restores it).
    @ViewBuilder
    private var name: some View {
        if editingName {
            TextField(profile.name, text: $nameDraft)
                .textFieldStyle(.plain)
                .font(.headline)
                .modifier(RenameField())
                .focused($nameFocused)
                .onSubmit { commitName() }
                .onExitCommand { clickAway.stop(); editingName = false }
                .onChange(of: nameFocused) { _, focused in
                    if !focused, editingName { commitName() }   // clicking elsewhere keeps the name
                }
                .onHover { nameHovered = $0 }
                .onDisappear { clickAway.stop() }
        } else {
            Text(profile.displayName).font(.headline).lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { startRename() }
                .contextMenu {
                    Button("Rename") { startRename() }
                    if profile.customName != nil {
                        Button("Use “\(profile.name)”") { profile.customName = nil }
                    }
                }
        }
    }

    private func startRename() {
        nameDraft = profile.displayName
        editingName = true
        DispatchQueue.main.async { nameFocused = true }
        clickAway.start([.leftMouseDown, .rightMouseDown]) { event in
            if !nameHovered { DispatchQueue.main.async { if editingName { commitName() } } }
            return event
        }
    }

    private func commitName() {
        clickAway.stop()
        editingName = false
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.customName = trimmed.isEmpty || trimmed == profile.name ? nil : trimmed
    }

    private var atDefault: Bool { profile.offset == profile.defaultOffset }

    private var builtInSpeakers: Bool {
        DeviceProfile.guessKind(name: profile.name, transport: profile.transport) == .macSpeakers
    }

    /// Waits for the wheel to settle, so a spin is one write rather than dozens.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            save()
        }
    }

    private func save() {
        saveTask?.cancel()
        saveTask = nil
        guard !model.isSnapshot, model.profiles[profile.uid] != profile else { return }
        model.save(profile)
    }
}

/// The device icon, doubling as the speakers/headphones switch: a click flips it (the symbol morphs),
/// and a small swap badge shows under the pointer.
private struct KindIcon: View {
    @Binding var kind: DeviceKind
    let uid: String
    /// What the speaker side means for this device (the Mac's own, or external).
    let speakers: DeviceKind
    let symbol: String
    @State private var hovering = false

    var body: some View {
        let choices = DeviceProfile.iconChoices
        let next = choices[((choices.firstIndex(of: symbol) ?? -1) + 1) % choices.count]
        Button {
            OffsetDefaults.shared.setSymbol(next, for: uid)
            let nextKind: DeviceKind = DeviceProfile.wornIcons.contains(next) ? .headphones : speakers
            if nextKind != kind { kind = nextKind }
        } label: {
            DeviceIcon(symbol: symbol, size: 34)
                .contentTransition(.symbolEffect(.replace))
                .brightness(hovering ? 0.05 : 0)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 15, height: 15)
                        .background(Circle().fill(.white))
                        .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                        .offset(x: 4, y: 4)
                        .scaleEffect(hovering ? 1 : 0.4)
                        .opacity(hovering ? 1 : 0)
                }
        }
        .buttonStyle(PressScale())
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.18), value: hovering)
        .accessibilityLabel("Icon: \(kind.label)")
        .accessibilityHint("Shows the next picture")
    }
}

/// A bare symbol: grey, brighter under the pointer, dimmer while pressed.
private struct IconButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration)
    }

    private struct IconButtonBody: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

/// The live level at the right of a device page's header: "72 dB" coloured by level, grey when quiet.
private struct HeaderLevel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let spl = model.liveSPL {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(Format.db(spl))
                        .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(Theme.levelColor(spl))
                        .contentTransition(.numericText())
                    Text("dB").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
                .animation(.snappy, value: Int(spl))
            } else {
                Text(model.volume.isSilent && model.liveDBFS != nil ? "Muted" : "Silent")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
        }
        .transition(.opacity)
    }
}

/// A small accent-tinted capsule, for an action offered in place (like "Save Offset").
struct TintedPill: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 10)
            .frame(height: 20)
            .background(Theme.accent.opacity(configuration.isPressed ? 0.28 : 0.16), in: Capsule())
            .contentShape(Capsule())
    }
}

/// Shrinks a touch while pressed.
private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// What the estimate takes as the device's volume, and where that comes from: "🔊 −28 dB · Set on the GameHub".
private struct VolumeCaption: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let v = model.volume
        let unknown = v.source == .fixed || (v.source == .hardware && model.gameHub.attenuation == nil)
        HStack(spacing: 5) {
            Image(systemName: v.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            Text(unknown ? "Volume unknown" : value(v)).monospacedDigit()
                .contentTransition(.numericText())
            // Only a box that does the volume itself (the GameHub) is worth naming.
            if v.source == .hardware {
                Text("·").foregroundStyle(.tertiary)
                Text(unknown ? "Change it once to set it" : "GameHub")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy(duration: 0.2), value: v.decibels)
    }

    private func value(_ v: VolumeInfo) -> String {
        if v.muted { return "Muted" }
        guard let db = v.decibels else { return "Off" }
        let text = db > -0.5 ? "Full volume" : "-\(Int((-db).rounded())) dB"   // a short dash reads better here
        return v.source == .typicalCurve ? "≈ " + text : text
    }
}

/// The Arctis Nova Pro Omni's base station: its state and the volume keys.
/// The GameHub's own EQ: ten bands, ±10 dB in half-dB steps, filtered in the box (no delay).
/// Drag a band; double-click it for 0 dB. Reset puts all ten back to flat.
private struct EqualizerCard: View {
    @Environment(AppModel.self) private var model
    @State private var gains: [Double] = []

    var body: some View {
        let hub = model.gameHub
        let current = gains.isEmpty ? (hub.eq ?? Array(repeating: 0, count: GameHub.eqFrequencies.count)) : gains
        let flat = current.allSatisfy { $0 == 0 }
        Card {
            Text("Equalizer").font(Theme.cardHeading).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .trailing) {
                    if !flat {
                        Button { update(Array(repeating: 0, count: current.count)) } label: {
                            Image(systemName: "arrow.counterclockwise").font(.system(size: 17, weight: .semibold))
                                .frame(width: 28, height: 26)
                        }
                        .buttonStyle(IconButton())
                        .offset(x: 7)
                        .accessibilityLabel("Flat")
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                    }
                }
                .animation(.snappy(duration: 0.2), value: flat)
            HStack(spacing: 0) {
                ForEach(Array(GameHub.eqFrequencies.enumerated()), id: \.offset) { i, hz in
                    EQBand(frequency: hz, gain: current[i]) { value in
                        var next = current
                        next[i] = value
                        update(next)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 140)
            .padding(.top, 4)
        }
        .disabled(hub.state == .absent)
        .opacity(hub.state == .absent ? 0.5 : 1)
        .onAppear { gains = hub.eq ?? Array(repeating: 0, count: GameHub.eqFrequencies.count) }
    }

    private func update(_ next: [Double]) {
        gains = next
        model.gameHub.set(eq: next)
    }
}

/// One band: a thin track with 0 dB in the middle, the accent filling from there to the knob.
private struct EQBand: View {
    let frequency: Int
    let gain: Double
    let change: (Double) -> Void
    @State private var hovering = false
    @State private var dragging = false

    var body: some View {
        VStack(spacing: 6) {
            // The value, while it's being looked at or moved.
            Text(gain == 0 ? "0" : String(format: "%+.1f", gain).replacingOccurrences(of: ".0", with: ""))
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .opacity(hovering || dragging ? 1 : 0)
            GeometryReader { geo in
                let h = geo.size.height, mid = h / 2
                let y = mid - CGFloat(gain / GameHub.eqRange.upperBound) * mid
                ZStack(alignment: .top) {
                    Capsule().fill(Color.secondary.opacity(0.25)).frame(width: 4)
                    Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 10, height: 1).offset(y: mid - 0.5)
                    Capsule().fill(Theme.accent)
                        .frame(width: 4, height: max(4, abs(y - mid) + 2))
                        .offset(y: min(y, mid) - 1)
                    Circle()
                        .fill(LinearGradient(colors: [.white, Color(white: 0.86)], startPoint: .top, endPoint: .bottom))
                        .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                        .frame(width: 13, height: 13)
                        .scaleEffect(hovering || dragging ? 1.15 : 1)
                        .offset(y: y - 6.5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        dragging = true
                        let raw = (mid - g.location.y) / mid * GameHub.eqRange.upperBound
                        let value = min(GameHub.eqRange.upperBound, max(GameHub.eqRange.lowerBound, (raw * 2).rounded() / 2))
                        if value != gain { change(value) }
                    }
                    .onEnded { _ in dragging = false })
                .simultaneousGesture(TapGesture(count: 2).onEnded { change(0) })
            }
            Text(frequency >= 1000 ? "\(frequency / 1000)k" : "\(frequency)")
                .font(.system(size: 9, weight: .medium)).foregroundStyle(Theme.accent.opacity(0.75))
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering || dragging)
        .accessibilityElement()
        .accessibilityLabel("\(frequency) Hz")
        .accessibilityValue("\(gain) dB")
        .accessibilityAdjustableAction { direction in
            change(min(10, max(-10, gain + (direction == .increment ? 0.5 : -0.5))))
        }
    }
}

private struct GameHubCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let hub = model.gameHub
        Card {
            // One row: the box and its state on the left, the volume keys on the right.
            HStack(spacing: 7) {
                Circle().fill(color(hub.state)).frame(width: 7, height: 7)
                Text("GameHub")
                Spacer()
                Text("Volume keys").foregroundStyle(.secondary)
                Toggle("Volume keys", isOn: $model.gameHubKeys)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.accent)
            }
            if model.volumeKeysNeedAccess {
                HStack {
                    Text("Needs Accessibility access")
                    Spacer()
                    Button("Allow") { VolumeKeys.openAccessibilitySettings() }.buttonStyle(.pill(.prominent))
                }
            }
            if hub.otherControllerRunning {
                Label("Quit and remove ArctisVolum", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func status(_ s: GameHub.State) -> String {
        switch s {
        case .absent: "Not connected"
        case .checking: "Connecting…"
        case .ready: "Connected"
        case .notResponding: "Not answering"
        }
    }

    private func color(_ s: GameHub.State) -> Color {
        switch s {
        case .ready: .green
        case .checking: .yellow
        case .notResponding: .orange
        case .absent: .secondary
        }
    }
}

/// "250 Ω" as a pill; the menu lists the impedances studio headphones most often come in, and Custom,
/// which turns the pill into a field for any other.
private struct ImpedanceMenu: View {
    let ohms: Double?
    let pick: (Double) -> Void
    @State private var frame: CGRect = .zero
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool
    /// A click anywhere but the field uses what was typed (a click on the panel doesn't take focus away).
    @State private var clickAway = EventWatcher()
    @State private var fieldHovered = false

    var body: some View {
        Group {
            if editing { field } else { button }
        }
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .animation(.snappy(duration: 0.2), value: editing)
    }

    private var button: some View {
        Button { show() } label: {
            // Semibold, like the tabs and the D/W/M picker; just "Ω" until one is picked.
            PillLabel(title: ohms.map(Self.label) ?? "Ω", weight: .semibold)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Impedance")
    }

    /// Type a number; Return or clicking away uses it, Escape leaves it as it was.
    private var field: some View {
        Pill {
            HStack(spacing: 4) {
                TextField("", text: $text, prompt: Text(ohms.map { Self.number($0) } ?? "250"))
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 40)
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { clickAway.stop(); editing = false }
                Text("Ω").foregroundStyle(.secondary)
            }
            .fontWeight(.semibold)
        }
        .fixedSize()
        .onHover { fieldHovered = $0 }
        .onAppear {
            focused = true
            clickAway.start([.leftMouseDown, .rightMouseDown]) { event in
                if !fieldHovered { DispatchQueue.main.async { if editing { commit() } } }
                return event
            }
        }
        .onDisappear { clickAway.stop() }
        // Focus going elsewhere (Tab, another window) keeps what was typed too, like Return.
        .onChange(of: focused) { _, f in if !f, editing { commit() } }
    }

    private func commit() {
        clickAway.stop()
        if let value = Double(text.replacingOccurrences(of: ",", with: ".")), (1...2000).contains(value) {
            withAnimation(.snappy(duration: 0.25)) { pick(value) }
        }
        editing = false
    }

    private func show() {
        let menu = NSMenu()
        var values = DeviceProfile.studioImpedances
        if let ohms, !values.contains(ohms) { values.append(ohms) }   // a typed one stays to pick again
        for z in values.sorted() {
            let item = ClosureMenuItem(Self.label(z)) {
                withAnimation(.snappy(duration: 0.25)) { pick(z) }
            }
            item.state = ohms == z ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(ClosureMenuItem("Custom…") {
            text = ""
            editing = true
        })
        // Right edges lined up with the pill's, which sits at the card's right.
        PanelMenu.popUp(menu, below: frame, width: frame.width, trailing: true)
    }

    private static func number(_ z: Double) -> String { z == z.rounded() ? "\(Int(z))" : Format.wheelValue(z) }
    private static func label(_ z: Double) -> String { "\(number(z)) Ω" }
}
