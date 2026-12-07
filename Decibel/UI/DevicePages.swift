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
                    // The same round icon as in Devices. A click connects or disconnects (Bluetooth), a
                    // double-click steps through the pictures, headphones to speakers to displays and Macs;
                    // headphones or speakers follows. The Mac's own speakers are what they are.
                    if builtInSpeakers && profile.kind == .macSpeakers {
                        OutputIcon(profile: profile, size: 34)
                    } else {
                        KindIcon(kind: $profile.kind, profile: profile,
                                 speakers: builtInSpeakers ? .macSpeakers : .externalSpeakers)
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
                    EqualizerCard(eq: model.gameHub.equalizer, present: model.gameHub.state != .absent)
                }
                // Sony's, in the headphones, while their control channel is open.
                if profile.transport == .bluetooth, model.sony.supports(profile.uid) {
                    EqualizerCard(eq: model.sony.equalizer,
                                  present: model.sony.uid == profile.uid && model.sony.state == .ready)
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
    @Environment(AppModel.self) private var model
    @Binding var kind: DeviceKind
    let profile: DeviceProfile
    /// What the speaker side means for this device (the Mac's own, or external).
    let speakers: DeviceKind
    @State private var hovering = false

    var body: some View {
        let uid = profile.uid
        OutputIcon(profile: profile, size: 34)
            .brightness(hovering ? 0.05 : 0)
            .contentShape(Circle())
            .onHover { hovering = $0 }
            .onTapGesture(count: 2) { nextIcon() }
            .onTapGesture {
                if model.canConnect(uid) { model.connectBluetooth(uid) }
                else if model.canDisconnect(uid) { model.disconnectBluetooth(uid) }
                else if model.canSwitch(to: uid), profile.transport == .bluetooth { model.useOutput(uid) }
            }
            .animation(.snappy(duration: 0.18), value: hovering)
            .accessibilityLabel("Icon: \(kind.label)")
            .accessibilityAction(named: "Next picture") { nextIcon() }
    }

    private func nextIcon() {
        let choices = DeviceProfile.iconChoices
        let next = choices[((choices.firstIndex(of: profile.symbol) ?? -1) + 1) % choices.count]
        OffsetDefaults.shared.setSymbol(next, for: profile.uid)
        let nextKind: DeviceKind = DeviceProfile.wornIcons.contains(next) ? .headphones : speakers
        if nextKind != kind { kind = nextKind }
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
/// The GameHub's own EQ (filtered in the box, so no delay): a curve through ten points you drag, a preset
/// menu (Manual is your own curve), and Save to keep the curve under a name.
private struct EqualizerCard: View {
    let eq: Equalizer
    /// Greyed out while the device is away.
    var present = true
    @State private var naming = false

    var body: some View {
        let hub = eq
        let gains = hub.eq ?? hub.flat
        let manual = hub.preset == nil
        let flat = gains.allSatisfy { $0 == 0 }
        Card {
            Text("Equalizer").font(Theme.cardHeading).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Hangs from the card's top padding, as far from the top as from the right, like Offset's.
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: 6) {
                        if naming {
                            PresetNameField { name in
                                naming = false
                                if let name { hub.save(named: name) }
                            }
                        } else {
                            if manual && !flat {
                                Button { hub.setManual(hub.flat) } label: {
                                    Image(systemName: "arrow.counterclockwise").font(.system(size: 17, weight: .semibold))
                                        .frame(width: 28, height: 26)
                                }
                                .buttonStyle(IconButton())
                                .accessibilityLabel("Reset")
                                Button("Save") { naming = true }
                                    .buttonStyle(IconButton())
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            EQPresetMenu(eq: hub)
                        }
                    }
                    .animation(.snappy(duration: 0.2), value: naming)
                    .animation(.snappy(duration: 0.2), value: manual && !flat)
                }
                .opacity(present ? 1 : 0.5)
            EQCurve(gains: gains, labels: hub.labels, range: hub.range, step: hub.step) { i, value in
                var next = gains
                next[i] = value
                hub.setManual(next)
            }
            .frame(height: 150)
            .padding(.top, 18)
            .opacity(present ? 1 : 0.5)
        }
        // Only what's on it fades while the device is away; the card itself stays like the others,
        // so its top edge (and the heading's distance from it) reads the same.
        .disabled(!present)
    }
}

/// "Manual ⌃⌄": your own curve, the ones you saved, then the built-in presets. A saved one that's on can
/// be deleted from here.
private struct EQPresetMenu: View {
    let eq: Equalizer
    @State private var frame: CGRect = .zero
    @State private var hovering = false

    var body: some View {
        let hub = eq
        // Sized and coloured like the D W M 6M Y tabs it sits under: 11 pt semibold, grey, on the same track.
        Button { show() } label: {
            HStack(spacing: 4) {
                Text(hub.preset ?? "Manual")
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 7, weight: .bold))
            }
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(hovering ? .primary : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .accessibilityLabel("Preset: \(hub.preset ?? "Manual")")
    }

    private func show() {
        let hub = eq
        let menu = NSMenu()
        func add(_ title: String, _ name: String?) {
            let item = ClosureMenuItem(title) { withAnimation(.smooth(duration: 0.3)) { hub.choose(name) } }
            item.state = hub.preset == name ? .on : .off
            menu.addItem(item)
        }
        add("Manual", nil)
        for p in hub.saved { add(p.name, p.name) }
        for p in hub.presets { add(p.name, p.name) }
        if let on = hub.preset, hub.isSaved(on) {
            let delete = ClosureMenuItem("Delete “\(on)”") { withAnimation(.smooth(duration: 0.3)) { hub.delete(named: on) } }
            delete.attributedTitle = NSAttributedString(string: delete.title, attributes: [
                .foregroundColor: NSColor.systemRed, .font: NSFont.menuFont(ofSize: 0)])
            menu.addItem(delete)
        }
        PanelMenu.popUp(menu, below: frame, width: frame.width, trailing: true)
    }
}

/// Names a curve to save: Return or a click elsewhere saves it, Escape doesn't.
private struct PresetNameField: View {
    let done: (String?) -> Void
    @State private var text = ""
    @State private var hovered = false
    @State private var clickAway = EventWatcher()
    @FocusState private var focused: Bool

    var body: some View {
        Pill {
            TextField("", text: $text, prompt: Text("Preset name"))
                .textFieldStyle(.plain)
                .frame(width: 110)
                .focused($focused)
                .onSubmit { finish(save: true) }
                .onExitCommand { finish(save: false) }
        }
        .fontWeight(.semibold)
        .fixedSize()
        .onHover { hovered = $0 }
        .onAppear {
            focused = true
            clickAway.start([.leftMouseDown, .rightMouseDown]) { event in
                if !hovered { DispatchQueue.main.async { finish(save: true) } }
                return event
            }
        }
        .onDisappear { clickAway.stop() }
    }

    private func finish(save: Bool) {
        clickAway.stop()
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        done(save && !name.isEmpty ? name : nil)
    }
}

/// The curve: a smooth line through the ten bands with the colour under it, like a music app's EQ.
/// Drag near a point to move it (half-dB steps, ±10 dB); double-click one for 0 dB.
private struct EQCurve: View {
    let gains: [Double]
    let labels: [String]
    let range: ClosedRange<Double>
    let step: Double
    let change: (Int, Double) -> Void
    @State private var active: Int?
    @State private var hovered: Int?
    @Environment(\.colorScheme) private var scheme

    private static let inset: CGFloat = 10
    private static let labelHeight: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let plot = CGSize(width: geo.size.width, height: geo.size.height - Self.labelHeight)
            let pts = points(in: plot)
            let curve = Self.curve(through: pts)
            ZStack(alignment: .topLeading) {
                // Grid: a faint line per band and 0 dB across, as thick as the Offset wheel's big ticks.
                Path { p in
                    for pt in pts { p.move(to: CGPoint(x: pt.x, y: 4)); p.addLine(to: CGPoint(x: pt.x, y: plot.height - 4)) }
                }
                .stroke(Color.primary.opacity(0.06), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                Path { p in p.move(to: CGPoint(x: 0, y: plot.height / 2)); p.addLine(to: CGPoint(x: plot.width, y: plot.height / 2)) }
                    .stroke(Color.primary.opacity(0.14), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                // The colour under the line, down to the bottom.
                Path { p in
                    p.addPath(curve)
                    if let last = pts.last, let first = pts.first {
                        p.addLine(to: CGPoint(x: last.x, y: plot.height))
                        p.addLine(to: CGPoint(x: first.x, y: plot.height))
                        p.closeSubpath()
                    }
                }
                .fill(Theme.accent.opacity(scheme == .dark ? 0.22 : 0.16))
                curve.stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                ForEach(pts.indices, id: \.self) { i in
                    let on = active == i || hovered == i
                    Circle().fill(.white)
                        .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
                        .frame(width: 8, height: 8)
                        .scaleEffect(on ? 1.35 : 1)
                        .position(pts[i])
                    if on {
                        Text(Self.label(gains[i]))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .position(x: pts[i].x, y: max(6, pts[i].y - 15))
                    }
                    Text(labels[i])
                        .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                        .fixedSize()
                        .position(x: pts[i].x, y: plot.height + Self.labelHeight / 2 + 2)
                }
            }
            .animation(.easeOut(duration: 0.12), value: hovered)
            .animation(.easeOut(duration: 0.12), value: active)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p): hovered = nearest(p.x, pts)
                case .ended: hovered = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let i = active ?? nearest(g.startLocation.x, pts)
                    active = i
                    let mid = plot.height / 2, span = mid - Self.inset
                    let raw = (mid - g.location.y) / span * range.upperBound
                    let value = min(range.upperBound, max(range.lowerBound, (raw / step).rounded() * step))
                    if value != gains[i] { change(i, value) }
                }
                .onEnded { _ in active = nil })
            .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { e in change(nearest(e.location.x, pts), 0) })
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Equalizer")
    }

    private func points(in size: CGSize) -> [CGPoint] {
        let n = gains.count, mid = size.height / 2, span = mid - Self.inset
        let step = (size.width - 2 * Self.inset) / CGFloat(max(1, n - 1))
        return gains.enumerated().map { i, g in
            CGPoint(x: Self.inset + CGFloat(i) * step, y: mid - CGFloat(g / range.upperBound) * span)
        }
    }

    private func nearest(_ x: CGFloat, _ pts: [CGPoint]) -> Int {
        pts.indices.min { abs(pts[$0].x - x) < abs(pts[$1].x - x) } ?? 0
    }

    /// Catmull-Rom through the points, as cubic Béziers.
    static func curve(through pts: [CGPoint]) -> Path {
        Path { p in
            guard let first = pts.first else { return }
            p.move(to: first)
            for i in 0..<(pts.count - 1) {
                let p0 = pts[max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(i + 2, pts.count - 1)]
                let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
                let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
                p.addCurve(to: p2, control1: c1, control2: c2)
            }
        }
    }

    static func label(_ g: Double) -> String {
        g == 0 ? "0 dB" : (g > 0 ? "+" : "−") + Format.wheelValue(abs(g)) + " dB"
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
