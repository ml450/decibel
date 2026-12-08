import SwiftUI
import AppKit

/// Back-button header used by the panel's sub-pages.
struct PageHeader: View {
    @Environment(AppModel.self) private var model
    let title: String

    var body: some View {
        ZStack {
            Text(L(title)).font(.headline)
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
    @State private var headerHovered = false
    @State private var showInfo = false
    @State private var headerHeight: CGFloat = 44
    @State private var infoHovered = false
    @State private var bubbleHovered = false
    @State private var clickMonitor: Any?
    @State private var renaming = false
    @State private var rightClicks = RightClickWatcher()
    @Environment(\.colorScheme) private var scheme

    init(profile: DeviceProfile) {
        _profile = State(initialValue: profile)
        // `--snapshot … --page device info`: with the ⓘ's bubble open.
        let args = CommandLine.arguments
        _showInfo = State(initialValue: args.contains("--snapshot") && args.contains("info"))
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Device")
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                // The device itself, on a card that is its switch: a click connects or disconnects it
                // (Bluetooth) or plays through it. The ⓘ on the right shows its details.
                // Like a row in the Bluetooth menu: the round icon, the name in 13 pt, on a soft grey pill.
                VStack(spacing: 0) {
                HStack(spacing: 10) {
                    OutputIcon(profile: profile, size: 30)
                    name
                    Spacer(minLength: 8)
                    // What the Bluetooth menu's ⓘ shows: name, type, firmware (the Mac: its macOS).
                    infoButton
                }
                .frame(minHeight: 32)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity((scheme == .dark ? 0.10 : 0.06) + (headerHovered && toggles ? 0.04 : 0)))
                }
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onHover { inside in
                    headerHovered = inside
                    if inside { rightClicks.start { menu($0) } } else { rightClicks.stop() }
                }
                .onDisappear { rightClicks.stop() }
                .animation(.smooth(duration: 0.3), value: headerHovered)
                .onTapGesture { if !renaming { toggle() } }
                .accessibilityAction(named: L("Rename")) { renaming = true }
                // The ⓘ's details in a bubble under it, over the cards below and inside the panel
                // (a popover would stick out past its edge).
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                .overlay(alignment: .topTrailing) {
                    if showInfo {
                        InfoBubble { DeviceInfoView(profile: profile, isMac: profile.transport == .builtIn, rename: rename) }
                            .fixedSize(horizontal: false, vertical: true)
                            .onHover { bubbleHovered = $0 }
                            .offset(y: headerHeight + 1)   // the arrow just under the card, pointing up at the ⓘ
                            .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topTrailing)))
                    }
                }
                .animation(.snappy(duration: 0.22), value: showInfo)
                .onChange(of: showInfo) { _, open in open ? watchClicks() : stopWatchingClicks() }
                .onDisappear(perform: stopWatchingClicks)
                }
                .zIndex(1)
                // How loud it's been first; the setting behind the numbers below it.
                if model.devicesEverUsed.contains(profile.uid) || model.device?.uid == profile.uid {
                    LevelsCard(summary: model.deviceSummary, device: profile.uid)
                }
                // The box's own EQ, above the offset: what it sounds like before how it's measured.
                if GameHub.isGameHubAudio(name: profile.name, transport: profile.transport),
                   model.gameHub.everSeen || model.gameHub.state != .absent {
                    EqualizerCard(eq: model.gameHub.equalizer)
                }
                // Sony's, in the headphones; sent over their control channel whenever it's open.
                if profile.transport == .bluetooth, model.sony.supports(profile.uid) {
                    EqualizerCard(eq: model.sony.equalizer)
                }
                // The Mac's speakers, AirPods and Bose have none Decibel can set, so it's Decibel's own,
                // on the sound on its way out.
                if model.hasSoftwareEQ(profile) {
                    EqualizerCard(eq: model.softwareEQ.equalizer(for: profile.uid))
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
            save()
            if model.statsDevice == profile.uid { model.statsDevice = nil }
        }
    }

    @ViewBuilder
    private var name: some View {
        if renaming {
            RenameField(current: profile.displayName, commit: rename, done: { renaming = false })
        } else {
            Text(profile.displayName).font(.system(size: 13)).lineLimit(1)
        }
    }

    /// Here and for the whole Mac where it can be. Saved with the rest of the page's changes.
    private func rename(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.customName = trimmed.isEmpty || trimmed == profile.name ? nil : trimmed
        model.renameInSystem(profile, to: trimmed)
    }

    /// Right-click the card: Rename.
    private func menu(_ event: NSEvent) -> Bool {
        guard !renaming else { return false }
        DispatchQueue.main.async {
            PopupMenu.show([.init(L("Rename")) { renaming = true }], for: event)
        }
        return true
    }

    /// Like a popover: a click anywhere outside the bubble closes it, and does nothing else (so it can't
    /// disconnect the device by landing on the card). The ⓘ itself still toggles it.
    private func watchClicks() {
        stopWatchingClicks()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            if infoHovered || bubbleHovered { return event }
            showInfo = false
            return nil
        }
    }

    private func stopWatchingClicks() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    private var infoButton: some View {
        Button { showInfo.toggle() } label: {
            Image(systemName: "info.circle").font(.system(size: 15))
                // Like every icon: grey, white under the pointer, the accent while its bubble is open.
                .foregroundStyle(showInfo ? Theme.accent : Color.primary)
                .opacity(infoHovered || showInfo ? 1 : 0.6)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { infoHovered = $0 }
        .animation(.smooth(duration: 0.3), value: infoHovered)
        .accessibilityLabel("Details")
    }

    /// Does a click on the card do something? (Bluetooth: connect or disconnect; else: play through it.)
    private var toggles: Bool {
        model.canConnect(profile.uid) || model.canDisconnect(profile.uid) || model.canSwitch(to: profile.uid)
    }

    private func toggle() {
        let uid = profile.uid
        if model.canConnect(uid) { model.connectBluetooth(uid) }
        else if model.canDisconnect(uid) { model.disconnectBluetooth(uid) }
        else if model.canSwitch(to: uid) { model.useOutput(uid) }
    }

    private var atDefault: Bool { profile.offset == profile.defaultOffset }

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

/// A bare symbol: grey, brighter under the pointer, dimmer while pressed.
/// A bare symbol, grey until hovered (the reset arrows).
struct IconButton: ButtonStyle {
    /// Showing something (an open bubble, the page it leads to): coloured like a press.
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration, active: active)
    }

    /// Every icon the same way: grey, white under the pointer, the accent while pressed (or active).
    private struct IconButtonBody: View {
        let configuration: Configuration
        let active: Bool
        @State private var hovering = false

        var body: some View {
            // Grey to white as a fade of one white, not a swap between two label colours: that steps.
            configuration.label
                .foregroundStyle(configuration.isPressed || active ? Theme.accent : Color.primary)
                .opacity(configuration.isPressed || active || hovering ? 1 : 0.6)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed || active)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.smooth(duration: 0.3), value: hovering)
        }
    }
}

/// The live level at the right of a device page's header: "72 dB" coloured by level, grey when quiet.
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

/// The Arctis Nova Pro Omni's base station: its state and the volume keys.
/// The GameHub's own EQ (filtered in the box, so no delay): a curve through ten points you drag, a preset
/// menu (Manual is your own curve), and Save to keep the curve under a name.
private struct EqualizerCard: View {
    let eq: Equalizer

    var body: some View {
        let gains = eq.eq ?? eq.flat
        let flat = gains.allSatisfy { $0 == 0 }
        Card {
            Text("Equalizer").font(Theme.cardHeading).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Only once the curve is changed: back to flat, level with the heading like Offset's.
                .overlay(alignment: .trailing) {
                    if !flat {
                        Button { withAnimation(.smooth(duration: 0.3)) { eq.setManual(eq.flat) } } label: {
                            Image(systemName: "arrow.counterclockwise").font(.system(size: 17, weight: .semibold))
                                .frame(width: 28, height: 26)
                        }
                        .buttonStyle(IconButton())
                        .accessibilityLabel("Reset")
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                .animation(.snappy(duration: 0.2), value: flat)
            EQCurve(gains: gains, labels: eq.labels, range: eq.range, step: eq.step) { i, value in
                var next = gains
                next[i] = value
                eq.setManual(next)
            }
            .frame(height: 150)
            .padding(.top, -6)   // the grid lines start just under the heading
        }
        // Always on: a curve set while the device is away is kept and sent when it's back.
    }
}

/// The curve: a smooth line through the ten bands with the colour under it, like a music app's EQ.
/// Drag near a point to move it (half-dB steps, ±10 dB); double-click one for 0 dB.
/// The gains as one animatable value, so the line, its fill and the dots are drawn from the same
/// in-between gains on every frame (a reset glides as one, with no dot trailing the line).
struct GainVector: VectorArithmetic {
    var values: [Double]

    static var zero: GainVector { GainVector(values: []) }

    private static func combine(_ a: GainVector, _ b: GainVector, _ op: (Double, Double) -> Double) -> GainVector {
        let n = max(a.values.count, b.values.count)
        return GainVector(values: (0..<n).map { i in
            op(i < a.values.count ? a.values[i] : 0, i < b.values.count ? b.values[i] : 0)
        })
    }
    static func + (a: GainVector, b: GainVector) -> GainVector { combine(a, b, +) }
    static func - (a: GainVector, b: GainVector) -> GainVector { combine(a, b, -) }
    mutating func scale(by rhs: Double) { values = values.map { $0 * rhs } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
}

private struct EQCurve: View, Animatable {
    var gains: [Double]

    var animatableData: GainVector {
        get { GainVector(values: gains) }
        set { if newValue.values.count == gains.count { gains = newValue.values } }
    }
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
                .stroke(Color.primary.opacity(0.06), style: StrokeStyle(lineWidth: Theme.mainLine, lineCap: .round))
                Path { p in p.move(to: CGPoint(x: 0, y: plot.height / 2)); p.addLine(to: CGPoint(x: plot.width, y: plot.height / 2)) }
                    .stroke(Color.primary.opacity(0.14), style: StrokeStyle(lineWidth: Theme.mainLine, lineCap: .round))
                // The colour under the line, fading out towards the bottom, inside the outer grid lines
                // (not under them, and no lower than they go), like Spotify's.
                Path { p in
                    p.addPath(curve)
                    if let last = pts.last, let first = pts.first {
                        p.addLine(to: CGPoint(x: last.x, y: plot.height - 4))
                        p.addLine(to: CGPoint(x: first.x, y: plot.height - 4))
                        p.closeSubpath()
                    }
                }
                // From the highest point down to where the grid lines end (the gradient is laid out over the
                // whole view, labels included, so its ends are set in the view's own units), easing out.
                .fill(LinearGradient(
                    stops: [.init(color: Theme.accent.opacity(scheme == .dark ? 0.4 : 0.28), location: 0),
                            .init(color: Theme.accent.opacity(scheme == .dark ? 0.22 : 0.15), location: 0.45),
                            .init(color: Theme.accent.opacity(scheme == .dark ? 0.07 : 0.05), location: 0.8),
                            .init(color: Theme.accent.opacity(0), location: 1)],
                    startPoint: UnitPoint(x: 0.5, y: (pts.map(\.y).min() ?? 0) / max(1, geo.size.height)),
                    endPoint: UnitPoint(x: 0.5, y: (plot.height - 4) / max(1, geo.size.height))))
                .mask {
                    if let first = pts.first, let last = pts.last {
                        Rectangle().frame(width: max(0, last.x - first.x - Theme.mainLine + 0.5))   // a quarter point under each line: no gap, no overhang
                            .position(x: (first.x + last.x) / 2, y: plot.height / 2)
                    }
                }
                curve.stroke(Theme.accent, style: StrokeStyle(lineWidth: Theme.line, lineCap: .round, lineJoin: .round))
                ForEach(pts.indices, id: \.self) { i in
                    let on = active == i || hovered == i
                    Circle().fill(.white)
                        .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
                        .frame(width: 8, height: 8)
                        .scaleEffect(on ? 1.35 : 1)
                        .position(pts[i])
                    Text(labels[i])
                        .font(.system(size: 9, weight: .medium)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .fixedSize()
                        .position(x: pts[i].x, y: plot.height + Self.labelHeight / 2 + 2)
                }
            }
            .animation(.smooth(duration: 0.3), value: hovered)
            .animation(.easeOut(duration: 0.12), value: active)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    // Only grows with the pointer actually on it (a drag still takes the nearest one).
                    let i = nearest(p.x, pts)
                    hovered = hypot(pts[i].x - p.x, pts[i].y - p.y) <= 9 ? i : nil
                case .ended: hovered = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let i = active ?? nearest(g.startLocation.x, pts)
                    active = i
                    let mid = plot.height / 2, span = mid - Self.inset
                    let raw = (mid - g.location.y) / span * range.upperBound
                    // Follows the pointer smoothly; the device gets it in its own steps (see Equalizer.set).
                    let value = min(range.upperBound, max(range.lowerBound, (raw * 20).rounded() / 20))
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
        case .absent: L("Not connected")
        case .checking: L("Connecting…")
        case .ready: L("Connected")
        case .notResponding: L("Not answering")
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
        menu.addItem(ClosureMenuItem(L("Custom…")) {
            text = ""
            editing = true
        })
        // Right edges lined up with the pill's, which sits at the card's right.
        PanelMenu.popUp(menu, below: frame, width: frame.width, trailing: true)
    }

    private static func number(_ z: Double) -> String { z == z.rounded() ? "\(Int(z))" : Format.wheelValue(z) }
    private static func label(_ z: Double) -> String { "\(number(z)) Ω" }
}


/// A device's details, as the Bluetooth menu's ⓘ shows them: its name, what kind it is and its firmware.
/// The Mac's own outputs have no firmware to speak of, so they show the macOS it runs.
private struct DeviceInfoView: View {
    let profile: DeviceProfile
    let isMac: Bool
    let rename: (String) -> Void
    @State private var details: DeviceDetails.Bluetooth?
    @State private var renaming = false
    @State private var nameHovered = false
    @State private var rightClicks = RightClickWatcher()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 10) {
            nameRow
            if isMac {
                group([("macOS", DeviceDetails.macOS)])
            } else {
                group([("Device Type", details?.type ?? profile.kind.label)]
                      + (details?.firmware.map { [("Version", $0)] } ?? []))
            }
        }
        .task {
            guard !isMac, profile.transport == .bluetooth,
                  let address = AppModel.bluetoothAddress(profile.uid) else { return }
            details = await DeviceDetails.bluetooth(address: address)
        }
    }

    /// A click on the name (or right-click → Rename) edits it right there.
    private var nameRow: some View {
        HStack {
            Text(L("Name"))
            Spacer(minLength: 12)
            if renaming {
                RenameField(current: profile.displayName, alignment: .trailing, commit: rename, done: { renaming = false })
            } else {
                Text(profile.displayName).lineLimit(1)
                    .foregroundStyle(nameHovered ? .primary : .secondary)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .contentShape(Rectangle())
        .onHover { inside in
            withAnimation(.smooth(duration: 0.3)) { nameHovered = inside }
            if inside {
                rightClicks.start { event in
                    guard !renaming else { return false }
                    DispatchQueue.main.async { PopupMenu.show([.init(L("Rename")) { renaming = true }], for: event) }
                    return true
                }
            } else { rightClicks.stop() }
        }
        .onDisappear { rightClicks.stop() }
        .onTapGesture { renaming = true }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(scheme == .dark ? 0.10 : 0.06)))
        .accessibilityAction(named: L("Rename")) { renaming = true }
    }

    private func group(_ rows: [(String, String)]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                if i > 0 { Divider().padding(.horizontal, 12) }
                HStack {
                    Text(L(row.0))
                    Spacer(minLength: 12)
                    Text(row.1).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(scheme == .dark ? 0.10 : 0.06)))
    }
}


/// A popover-like bubble that stays inside the panel, its arrow pointing up at the ⓘ (21 pt in from the
/// card's right edge), in one outline with the arrow.
struct InfoBubble<Content: View>: View {
    @ViewBuilder let content: Content
    static var width: CGFloat { 270 }
    static var arrow: CGFloat { 9 }

    var body: some View {
        let shape = BubbleShape(arrowX: Self.width - 21, arrow: Self.arrow)
        content
            .padding(10)
            .frame(width: Self.width)
            .padding(.top, Self.arrow)
            .modifier(BubbleGlass(shape: shape))
            .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
    }
}

/// Liquid Glass in the bubble's outline (macOS 26); before that, and in snapshots, which can't draw glass,
/// frosted material with a light rim.
struct BubbleGlass: ViewModifier {
    let shape: BubbleShape
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26, *), !CommandLine.arguments.contains("--snapshot") {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(shape.fill(.regularMaterial))
                .overlay(shape.stroke(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.08)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
        }
    }
}

/// A rounded rectangle with an arrow on its top edge, as one outline (so glass and borders follow both).
struct BubbleShape: Shape {
    let arrowX: CGFloat
    let arrow: CGFloat

    func path(in rect: CGRect) -> Path {
        let r: CGFloat = 16, top = rect.minY + arrow, half: CGFloat = 12
        // The arrow sits near the right corner; that corner gets smaller so the edge never doubles back
        // (which is what drew the crack).
        let rr = max(4, min(r, rect.maxX - (arrowX + half)))
        return Path { p in
            p.move(to: CGPoint(x: rect.minX + r, y: top))
            // One smooth bump, no corners: glass bends light at every kink, so a sharp tip looks broken.
            p.addLine(to: CGPoint(x: arrowX - half, y: top))
            p.addCurve(to: CGPoint(x: arrowX, y: rect.minY),
                       control1: CGPoint(x: arrowX - half * 0.45, y: top),
                       control2: CGPoint(x: arrowX - half * 0.3, y: rect.minY))
            p.addCurve(to: CGPoint(x: arrowX + half, y: top),
                       control1: CGPoint(x: arrowX + half * 0.3, y: rect.minY),
                       control2: CGPoint(x: arrowX + half * 0.45, y: top))
            p.addLine(to: CGPoint(x: rect.maxX - rr, y: top))
            p.addArc(center: CGPoint(x: rect.maxX - rr, y: top + rr), radius: rr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
            p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
            p.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
            p.addLine(to: CGPoint(x: rect.minX, y: top + r))
            p.addArc(center: CGPoint(x: rect.minX + r, y: top + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
            p.closeSubpath()
        }
    }
}

/// A ? for a card's top-right corner: a short explanation in a bubble like the device page's ⓘ. A click anywhere
/// else closes it. `top` lines it up with what's beside it.
struct HelpButton: View {
    let label: String
    var snapshotArg = ""
    let text: String
    var top: CGFloat = 9
    @State private var open = false
    @State private var buttonHovered = false
    @State private var bubbleHovered = false
    @State private var clickMonitor: Any?

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: "questionmark.circle").font(.system(size: 17))
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(IconButton(active: open))
        .onHover { buttonHovered = $0 }
        .animation(.smooth(duration: 0.3), value: buttonHovered)
        .accessibilityLabel(L(label))
        // Centred 21 pt from the card's right edge, where the bubble's arrow points.
        .padding(.top, top)
        .padding(.trailing, 9)
        .overlay(alignment: .topTrailing) {
            if open {
                InfoBubble {
                    Text(L(text))
                        .font(.system(size: 13))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                }
                .fixedSize(horizontal: false, vertical: true)
                .onHover { bubbleHovered = $0 }
                .offset(y: top + 24 + 1)
                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topTrailing)))
            }
        }
        .animation(.snappy(duration: 0.22), value: open)
        .onChange(of: open) { _, now in now ? watch() : unwatch() }
        .onDisappear(perform: unwatch)
        .onAppear {
            // `--snapshot … <snapshotArg>`: with the bubble open.
            let args = CommandLine.arguments
            if !snapshotArg.isEmpty, args.contains("--snapshot"), args.contains(snapshotArg) { open = true }
        }
    }

    private func watch() {
        unwatch()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            if buttonHovered || bubbleHovered { return event }
            open = false
            return nil
        }
    }

    private func unwatch() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }
}
