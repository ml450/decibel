import AppKit
import SwiftUI

/// "Hearing | Loudness | Calibrate" at the top of the panel.
struct PanelTabs: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: PanelPage?

    /// The labels are drawn three times: grey, brighter under the hover pill, and white under the accent
    /// thumb. So the colour changes exactly where the pills are as they move, and no label ever
    /// switches style mid-animation (which flickered for a frame or two).
    /// Hovering the tab next to the thumb grows a soft pill out of it to cover both, so they read as one
    /// shape; a tab further away gets the pill on its own, so the tab between stays as it is.
    var body: some View {
        let current = Self.index(of: model.page)
        let hoverIndex = hovered.map(Self.index(of:))
        let hoverOn = hoverIndex != nil && hoverIndex != current
        let span: (Int, Int) = {
            guard hoverOn, let h = hoverIndex else { return (current, current) }
            return abs(h - current) == 1 ? (min(h, current), max(h, current)) : (h, h)
        }()
        ZStack {
            labels(interactive: true).foregroundStyle(.secondary)
            labels(interactive: false).foregroundStyle(.primary)
                .mask { segment(hoverIndex ?? current, through: hoverIndex ?? current).opacity(hoverOn ? 1 : 0) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            labels(interactive: false).foregroundStyle(.white)
                .mask { segment(current, through: current) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .background {
            ZStack {
                segment(span.0, through: span.1)
                    .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.14 : 0.09))
                    .opacity(hoverOn ? 1 : 0)
                segment(current, through: current).foregroundStyle(Theme.accent)
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
        .animation(.snappy(duration: 0.25), value: current)
        .animation(.snappy(duration: 0.2), value: hoverOn)
        .animation(.snappy(duration: 0.2), value: hoverIndex)   // gliding from one hovered tab to the next
    }

    private func labels(interactive: Bool) -> some View {
        HStack(spacing: 0) {
            tab("Hearing", symbol: "ear", page: .home, interactive: interactive)
            tab("Loudness", symbol: "waveform", page: .loudness, live: model.loudnessRunning, interactive: interactive)
            tab("Calibrate", symbol: "slider.horizontal.3", page: .calibrate, live: model.calibrating, interactive: interactive)
        }
    }

    static let count = 3

    /// Where a page sits in the bar: 0 = Hearing, 1 = Loudness, 2 = Calibrate.
    static func index(of page: PanelPage) -> Int {
        switch page {
        case .loudness: 1
        case .calibrate: 2
        default: 0
        }
    }

    /// The track from one tab through another, as one capsule.
    private func segment(_ first: Int, through last: Int) -> some View {
        GeometryReader { geo in
            let w = geo.size.width / CGFloat(Self.count)
            Capsule()
                .frame(width: w * CGFloat(last - first + 1))
                .offset(x: CGFloat(first) * w)
        }
    }

    @ViewBuilder
    private func tab(_ title: String, symbol: String, page: PanelPage, live: Bool = false, interactive: Bool) -> some View {
        let label = HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
            Text(title)
            if live && model.page != page {
                Circle().fill(.red).frame(width: 6, height: 6)   // measuring in the background
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 5)
        if interactive {
            label
                .contentShape(Capsule())
                .onHover { inside in
                    if inside { hovered = page } else if hovered == page { hovered = nil }
                }
                .onTapGesture { withAnimation(.snappy(duration: 0.25)) { model.page = page } }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(model.page == page ? [.isButton, .isSelected] : .isButton)
        } else {
            label
        }
    }
}

/// LUFS meter in the style of a mixer's loudness panel: M, S and TP bars plus the key numbers.
struct LoudnessTab: View {
    @Environment(AppModel.self) private var model
    /// The custom target being created or edited in the inline row (nil = row hidden).
    @State private var editing: CustomLoudnessTarget?
    /// Lets the big Start button glide into the Pause button.
    @Namespace private var controls

    var body: some View {
        let r = model.loudness
        let target = model.loudnessTarget
        let goal = model.targetLUFS

        VStack(alignment: .leading, spacing: 10) {
            if let draft = editing {
                Card { CustomTargetEditor(draft: draft, editing: $editing) }
                    .id(draft.id)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Card {
                // Target and source live in the card they set.
                HStack(spacing: 6) {
                    TargetMenu(editing: $editing)
                    if case .custom(let current) = target, editing == nil {
                        Button { withAnimation(.smooth(duration: 0.2)) { editing = current } } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if model.canPickLoudnessSource { SourceMenu() }
                }
                Spacer(minLength: 8)
                Group {
                    if r == nil {
                        // Nothing measured yet: the card is one big Start button.
                        VStack(spacing: 10) {
                            RoundButton(symbol: "play.fill", size: 72, prominent: true) {
                                withAnimation(.smooth(duration: 0.35)) { model.startLoudness() }
                            }
                            .matchedGeometryEffect(id: "primary", in: controls)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(PanelView.tabsSpace)).midY } action: {
                                // Unaffected by the tab's own slide: that's an offset, not layout.
                                if model.startButtonMidY != $0 { model.startButtonMidY = $0 }
                            }
                            Text("Start measuring").font(.system(size: 13, weight: .semibold))
                        }
                        .transition(.opacity)
                    } else {
                        VStack(spacing: 2) {
                            Text("Integrated")   // a heading like Average and Offset
                                .font(Theme.cardHeading)
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(r?.integrated.map(Self.number) ?? "–")
                                    .font(.system(size: 56, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(r?.integrated.map { Self.color($0 - goal) } ?? .secondary)
                                    .contentTransition(.numericText())
                                if r?.integrated != nil {
                                    Text("LUFS").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                                }
                            }
                            let note = verdict(r, target, goal)
                            if !note.isEmpty {
                                Text(note)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: 240)
                            }
                            if let notice = model.loudnessNotice {
                                Label(notice, systemImage: "pause.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .padding(.top, 10)
                                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                            }
                            HStack(spacing: 14) {
                                RoundButton(symbol: model.loudnessRunning ? "pause.fill" : "play.fill", size: 44,
                                            prominent: true) {
                                    withAnimation(.smooth(duration: 0.25)) {
                                        model.loudnessRunning ? model.stopLoudness() : model.startLoudness()
                                    }
                                }
                                .matchedGeometryEffect(id: "primary", in: controls)
                                RoundButton(symbol: "arrow.counterclockwise", size: 44) {
                                    withAnimation(.smooth(duration: 0.25)) { model.resetLoudness() }
                                }
                            }
                            .padding(.top, 14)
                        }
                        .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity)
                Spacer(minLength: 12)

                // The same readings as DaVinci Resolve's loudness meter.
                VStack(spacing: 12) {
                    LiveBar(title: "Short", value: r?.shortTerm, target: goal)
                    LiveBar(title: "Short Max", value: r?.shortTermMax, target: goal)
                    LiveBar(title: "Integrated", value: r?.integrated, target: goal)
                }

                Divider().padding(.vertical, 4)

                HStack(alignment: .top, spacing: 0) {
                    stat("Range (LU)", r?.range, unit: "LU")
                    stat("True Peak", r?.truePeak, unit: "dBTP", warn: (r?.truePeak ?? -100) > -1)
                }
            }
            .frame(maxHeight: .infinity)

        }
        .padding(12)
    }

    private func stat(_ title: String, _ value: Double?, unit: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value.map(Self.number) ?? "–")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(value == nil ? .secondary : warn ? Theme.loud : .primary)
                if value != nil { Text(unit).font(.system(size: 10)).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func verdict(_ r: LoudnessReading?, _ target: LoudnessTarget, _ goal: Double) -> String {
        guard let r else { return "" }
        guard let integrated = r.integrated else {
            return model.loudnessRunning ? "Listening…" : "No sound measured."
        }
        let diff = integrated - goal
        let time = " · \(Self.duration(r.seconds))"
        if abs(diff) < 1 { return "On target" + time }
        let amount = String(format: "%.1f", abs(diff))
        let goalText = Self.number(goal).replacingOccurrences(of: ".0", with: "")
        return (diff > 0
            ? "\(amount) LU louder than \(goalText) LUFS.\(target.tooLoudNote)"
            : "\(amount) LU quieter than \(goalText) LUFS.") + time
    }

    /// Green within ±1 LU of the target, yellow within ±2, orange beyond.
    static func color(_ diff: Double) -> Color {
        abs(diff) < 1 ? Theme.safe : abs(diff) < 2 ? .yellow : Theme.loud
    }

    static func number(_ v: Double) -> String {
        String(format: "%.1f", v).replacingOccurrences(of: "-", with: "−")
    }

    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// One loudness reading as a horizontal bar, with a tick at the target.
private struct LiveBar: View {
    let title: String
    let value: Double?
    let target: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(value.map(LoudnessTab.number) ?? "–")
                    .font(.caption.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(value == nil ? .secondary : .primary)
            }
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(color)
                        .frame(width: value.map { Meter.y($0, w) } ?? 0)
                        .animation(.linear(duration: 0.15), value: value)
                    Rectangle().fill(Color.primary.opacity(0.8))
                        .frame(width: 2, height: 12)
                        .offset(x: Meter.y(target, w) - 1)
                }
            }
            .frame(height: 8)
        }
    }

    private var color: Color {
        guard let value else { return Theme.accent }
        return value > target + 1 ? Theme.loud : value >= target - 1 ? Theme.safe : Theme.accent
    }
}

/// Shared scale for the meter bars: −60 to 0.
enum Meter {
    static let range: ClosedRange<Double> = -60...0
    static let labelHeight: CGFloat = 16

    static func y(_ value: Double, _ height: CGFloat) -> CGFloat {
        let v = min(max(value, range.lowerBound), range.upperBound)
        return height * CGFloat((v - range.lowerBound) / (range.upperBound - range.lowerBound))
    }
}

private struct MeterScale: View {
    let target: Double
    let height: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(width: 22, height: Meter.labelHeight)
            ZStack(alignment: .bottomTrailing) {
                Color.clear
                ForEach([0, -10, -20, -30, -40, -50, -60] + [target], id: \.self) { v in
                    Text(LoudnessTarget.format(v))
                        .font(.system(size: 9, weight: v == target ? .bold : .regular).monospacedDigit())
                        .foregroundStyle(v == target ? Color.primary : Color.secondary)
                        .offset(y: -Meter.y(v, height) + 5)
                }
            }
            .frame(width: 22, height: height)
        }
    }
}

/// One vertical bar. LUFS bars colour by distance to the target; the TP bar warns above its ceiling.
private struct MeterBar: View {
    let label: String
    let value: Double?
    let target: Double?
    var ceiling: Double? = nil
    let height: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(height: Meter.labelHeight, alignment: .top)
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.15))
                RoundedRectangle(cornerRadius: 3)
                    .fill(color)
                    .frame(height: value.map { Meter.y($0, height) } ?? 0)
                    .animation(.linear(duration: 0.1), value: value)
                if let target {
                    Rectangle().fill(Color.primary.opacity(0.7)).frame(height: 1)
                        .offset(y: -Meter.y(target, height))
                }
            }
            .frame(width: 16, height: height)
        }
    }

    private var color: Color {
        guard let value else { return Theme.accent }
        if let ceiling { return value > ceiling ? Theme.loud : Theme.accent }
        guard let target else { return Theme.accent }
        return value > target + 1 ? Theme.loud : value >= target - 1 ? Theme.safe : Theme.accent
    }
}

/// A round icon button: accent-filled for the main action, soft grey otherwise.
private struct RoundButton: View {
    let symbol: String
    let size: CGFloat
    var prominent = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .offset(x: symbol == "play.fill" ? size * 0.03 : 0)   // optically centre the triangle
                .frame(width: size, height: size)
                .background(Circle().fill(prominent ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.secondary.opacity(0.15))))
                .brightness(hovering ? 0.06 : 0)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A menu inside the card: a heading with pop-up arrows rather than a pill, greyed in on hover.
private struct MenuLabel: View {
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .semibold)) }
            Text(title).fontWeight(.semibold)
            if let detail { Text(detail).foregroundStyle(.secondary) }
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .padding(.leading, 1)
        }
        .font(.system(size: 13))
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(hovering ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .padding(.horizontal, -7)   // the text, not the hover box, lines up with the card's edge
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// Built-in and saved targets, plus "New Target…". Editing and deleting live in the inline editor.
private struct TargetMenu: View {
    @Environment(AppModel.self) private var model
    @Binding var editing: CustomLoudnessTarget?
    @State private var frame: CGRect = .zero

    /// An AppKit menu rather than SwiftUI's: only AppKit lines the LUFS values up on the right.
    var body: some View {
        Button { show() } label: {
            MenuLabel(title: model.loudnessTarget.title, detail: model.loudnessTarget.value)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .accessibilityLabel("Target: \(model.loudnessTarget.label)")
    }

    private func show() {
        let builtIn = LoudnessTarget.builtIn, custom = model.customTargets.map { LoudnessTarget.custom($0) }
        let all = builtIn + custom
        let titles = PanelMenu.columns(all.map { ($0.title, $0.value) })
        let menu = NSMenu()
        for (i, target) in all.enumerated() {
            let item = ClosureMenuItem(target.label) {
                withAnimation(.smooth(duration: 0.25)) { model.loudnessTarget = target }
            }
            item.attributedTitle = titles[i]
            item.state = model.loudnessTarget == target ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(ClosureMenuItem("Custom Target") {
            withAnimation(.smooth(duration: 0.2)) { editing = CustomLoudnessTarget(name: "", lufs: -16) }
        })
        PanelMenu.popUp(menu, below: frame, width: frame.width)
    }
}

/// Which audio the loudness meter listens to: everything, or one app. An AppKit menu, like the others:
/// as wide as the pill and the same gap under it.
private struct SourceMenu: View {
    @Environment(AppModel.self) private var model
    @State private var frame: CGRect = .zero

    var body: some View {
        Button { show() } label: {
            MenuLabel(title: model.loudnessSource ?? "All audio",
                      symbol: model.loudnessSource == nil ? "speaker.wave.2" : "app.badge")
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .accessibilityLabel("Source: \(model.loudnessSource ?? "All audio")")
    }

    private func show() {
        let apps = model.audioApps
        var options: [(String, String?)] = [("All audio", nil)] + apps.map { ($0, $0) }
        if let chosen = model.loudnessSource, !apps.contains(chosen) { options.append(("\(chosen) (not running)", chosen)) }
        let menu = NSMenu()
        for (title, source) in options {
            let item = ClosureMenuItem(title) { model.loudnessSource = source }
            item.state = model.loudnessSource == source ? .on : .off
            menu.addItem(item)
        }
        PanelMenu.popUp(menu, below: frame, width: frame.width)
    }
}

/// Inline editor for a custom target: name, value, and Delete (when it already exists) / Cancel / Save.
private struct CustomTargetEditor: View {
    @Environment(AppModel.self) private var model
    @Binding var editing: CustomLoudnessTarget?
    private let original: CustomLoudnessTarget
    @State private var name: String
    @State private var value: String
    @FocusState private var focus: Field?

    private enum Field { case name, value }

    init(draft: CustomLoudnessTarget, editing: Binding<CustomLoudnessTarget?>) {
        original = draft
        _editing = editing
        _name = State(initialValue: draft.name)
        _value = State(initialValue: LoudnessTarget.format(draft.lufs))
    }

    private var exists: Bool { model.customTargets.contains { $0.id == original.id } }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("Name, e.g. Podcast", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .name)
                    .onSubmit(save)
                TextField("−16", text: $value)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .focused($focus, equals: .value)
                    .onSubmit(save)
                Text("LUFS").foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if exists {
                    Button("Delete", role: .destructive) {
                        model.deleteCustomTarget(original.id)
                        close()
                    }
                    .buttonStyle(.pill(.destructive, wide: true))
                }
                Button("Cancel") { close() }.buttonStyle(.pill(wide: true))
                Button(exists ? "Save" : "Add", action: save)
                    .buttonStyle(.pill(.prominent, wide: true))
                    .disabled(Self.parse(value) == nil)
            }
        }
        .onAppear { focus = .name }
        .onExitCommand(perform: close)
    }

    private func save() {
        guard let lufs = Self.parse(value) else { return }
        var target = original
        target.name = name.trimmingCharacters(in: .whitespaces)
        target.lufs = lufs
        model.saveCustomTarget(target)
        close()
    }

    private func close() {
        withAnimation(.smooth(duration: 0.2)) { editing = nil }
    }

    /// Accepts "16", "−16", "-16,5" and "−16 LUFS"; positive numbers mean negative LUFS.
    static func parse(_ text: String) -> Double? {
        let cleaned = text
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "LUFS", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespaces)
        guard let value = Double(cleaned), value != 0, abs(value) <= 40 else { return nil }
        return -abs(value)
    }
}
