import AppKit
import SwiftUI

/// "Hearing | Loudness | Calibrate" at the top of the panel.
struct PanelTabs: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: PanelPage?
    @State private var width: CGFloat = 0
    /// Held down on a tab: dragging along the bar switches to whichever tab is under the pointer.
    @State private var pressing = false
    /// The pointer is over the bar, where a mouse's plain wheel goes from tab to tab.
    @MainActor static var pointerInside = false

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
            labels(interactive: false).foregroundStyle(Theme.onAccent)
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
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !pressing { pressing = true; hovered = nil }
                    pick(at: value.location.x)
                }
                .onEnded { _ in pressing = false }
        )
        .onHover { Self.pointerInside = $0 }
        .onDisappear { Self.pointerInside = false }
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
    private static let pages: [PanelPage] = [.home, .loudness, .calibrate]

    /// The tab under x, chosen the moment the button goes down and again as it moves along the bar.
    private func pick(at x: CGFloat) {
        guard width > 0 else { return }
        let i = max(0, min(Self.count - 1, Int(x / (width / CGFloat(Self.count)))))
        let page = Self.pages[i]
        guard Self.index(of: model.page) != i else { return }
        withAnimation(.snappy(duration: 0.25)) { model.page = page }
    }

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
            Text(L(title))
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
                    guard !pressing else { return }
                    if inside { hovered = page } else if hovered == page { hovered = nil }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAction { withAnimation(.snappy(duration: 0.25)) { model.page = page } }
                .accessibilityAddTraits(model.page == page ? [.isButton, .isSelected] : .isButton)
        } else {
            label
        }
    }
}

/// LUFS meter in the style of a mixer's loudness panel: M, S and TP bars plus the key numbers.
struct LoudnessTab: View {
    @Environment(AppModel.self) private var model
    /// Lets the big Start button glide into the Pause button.
    @Namespace private var controls
    /// A file is being dragged over the card.
    @State private var dropTargeted = CommandLine.arguments.contains("--snapshot") && CommandLine.arguments.contains("dropping")
    /// The graph fills the card (the fullscreen button by it), with everything else out of the way.
    @State private var fullGraph = CommandLine.arguments.contains("--snapshot") && CommandLine.arguments.contains("fullgraph")
    /// How tall the card is with everything in it, so the graph can take all of that.
    @State private var cardHeight: CGFloat = 495
    /// The parts that change when the graph goes full screen or back, fading in.
    @State private var changing: Double = 1
    /// Where the number starts on the card, so it stays put in full screen.
    @State private var readoutTop: CGFloat = 55
    private static let cardSpace = "loudnessCard"

    /// Switched at once, so the number and buttons (in the same place either way) don't flicker; only what
    /// changes (the graph, the bars) fades in.
    private func toggleFullGraph() {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            changing = 0
            fullGraph.toggle()
        }
        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.3)) { changing = 1 } }
    }

    var body: some View {
        let r = model.loudness
        let target = model.loudnessTarget
        let goal = model.targetLUFS

        VStack(alignment: .leading, spacing: 10) {
            Card {
              if fullGraph, let curve = r?.curve, curve.values.count >= 2 {
                // The graph as big as it gets, under the number and buttons (the target stays in the top row),
                // all as tall as the card was.
                // Number, buttons and the graph's own buttons stay exactly where they were on the card.
                VStack(spacing: 20) {
                    readout(r, target, goal)
                        .padding(.top, max(30, readoutTop - 12))   // the card's padding is 12
                    GeometryReader { geo in
                        LoudnessTimeline(curve: curve, target: goal, height: max(80, geo.size.height - 40),
                                         showsTimes: true, expanded: true) { toggleFullGraph() }
                    }
                    .opacity(changing)
                }
                .frame(height: max(260, cardHeight - 24))
              } else {
                // The top row is the ?'s (top right); top left is kept for a history button.
                Spacer(minLength: 8)
                Group {
                    if let progress = model.fileProgress {
                        // A dropped file: a ring filling up where the Start button was.
                        VStack(spacing: 10) {
                            ZStack {
                                Circle().stroke(Color.primary.opacity(0.12), lineWidth: 6)
                                Circle().trim(from: 0, to: progress.done)
                                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.1), value: progress.done)
                                Text("\(Int((progress.done * 100).rounded()))%")
                                    .font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                            }
                            .frame(width: 72, height: 72)
                            Text(progress.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                                .padding(.horizontal, 30)
                        }
                        .transition(.opacity)
                    } else if r == nil {
                        // Nothing measured yet: the card is one big Start button; with a file over it, a drop target.
                        VStack(spacing: 10) {
                            RoundButton(symbol: dropTargeted ? "arrow.down.doc.fill" : "play.fill", size: 72, prominent: true) {
                                withAnimation(.smooth(duration: 0.35)) { model.startLoudness() }
                            }
                            .scaleEffect(dropTargeted ? 1.08 : 1)
                            .matchedGeometryEffect(id: "primary", in: controls)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(PanelView.tabsSpace)).midY } action: {
                                // Unaffected by the tab's own slide: that's an offset, not layout.
                                if model.startButtonMidY != $0 { model.startButtonMidY = $0 }
                            }
                            .accessibilityLabel("Start measuring")
                            // What to do, under the button (the target it's measured against is at the top).
                            // Like "Connect two headsets" under Calibrate's circle.
                            Text(dropTargeted ? "Drop to measure" : "Play, or drop a file")
                                .font(.system(size: 15, weight: .semibold))
                                .contentTransition(.opacity)
                            if let notice = model.loudnessNotice {
                                Text(notice).font(.caption).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center).frame(maxWidth: 240)
                                    .transition(.opacity)
                            }
                        }
                        .animation(.smooth(duration: 0.25), value: dropTargeted)
                        .transition(.opacity)
                    } else {
                        VStack(spacing: 2) {
                            readout(r, target, goal)
                                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.cardSpace)).minY } action: {
                                    if !fullGraph { readoutTop = $0 }
                                }
                            // Where it got loud: the whole measurement so far, the loudest moment marked. Its room
                            // is kept from the start, so nothing moves when it arrives; it fades in like the rest.
                            ZStack {
                                if let curve = r?.curve, curve.values.count >= 2 {
                                    LoudnessTimeline(curve: curve, target: goal, height: 50, expanded: false) {
                                        toggleFullGraph()
                                    }
                                    .transition(.opacity)
                                }
                            }
                            .frame(height: Self.timelineHeight, alignment: .top)
                            // Its lower part reaches into the room above the bars, so the readout doesn't move.
                            .padding(.bottom, -16)
                            .padding(.top, 18)
                            .opacity(changing)
                            .animation(.easeInOut(duration: 0.4), value: (r?.curve?.values.count ?? 0) >= 2)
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
                .opacity(changing)

                Divider().padding(.vertical, 4).opacity(changing)

                HStack(alignment: .top, spacing: 0) {
                    stat("Range (LU)", r?.range, unit: "LU")
                    stat("True Peak", r?.truePeak, unit: "dBTP", warn: (r?.truePeak ?? -100) > -1)
                }
                .opacity(changing)
              }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !fullGraph { cardHeight = $0 } }
            .coordinateSpace(name: Self.cardSpace)
            // The same corner spot as Calibrate's ?.
            .overlay(alignment: .topTrailing) {
                HelpButton(label: "What is LUFS?", snapshotArg: "why", text: Self.help)
            }
            .overlay(alignment: .topLeading) {
                HistoryButton()
            }
            // The target sits in the top row, between History and ?, all along (drag it to change it before
            // measuring; while measuring it stays put).
            .overlay(alignment: .top) {
                TargetValue(compact: true).fixedSize()
                    .padding(.top, 11)   // centred on the History and ? icons, no taller than them
            }
            // Drop an audio or video file anywhere on the card to measure all of it at once.
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.accent, lineWidth: 2)
                    .opacity(dropTargeted ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: dropTargeted)
                    .allowsHitTesting(false)
            }
            // Always all apps now that there's no picker (an app chosen before would be stuck).
            .onAppear { if model.loudnessSource != nil, model.loudness == nil { model.loudnessSource = nil } }
            .modifier(FileDrop(targeted: $dropTargeted, enabled: !model.loudnessRunning) { url in
                withAnimation(.smooth(duration: 0.3)) { model.measureFile(url) }
            })
            .frame(maxHeight: .infinity)

        }
        .padding(12)
    }

    private func stat(_ title: String, _ value: Double?, unit: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(L(title)).font(.caption).foregroundStyle(.secondary)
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

    /// The big number, the time under it and Play/Reset/Save: on the card, and over the full-screen graph.
    @ViewBuilder
    private func readout(_ r: LoudnessReading?, _ target: LoudnessTarget, _ goal: Double) -> some View {
        VStack(spacing: 2) {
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
                // A file's result is final: nothing to pause or resume.
                if model.loudnessFile == nil {
                    RoundButton(symbol: model.loudnessRunning ? "pause.fill" : "play.fill", size: 44,
                                prominent: true) {
                        withAnimation(.smooth(duration: 0.25)) {
                            model.loudnessRunning ? model.stopLoudness() : model.startLoudness()
                        }
                    }
                    .matchedGeometryEffect(id: "primary", in: controls)
                }
                RoundButton(symbol: "arrow.counterclockwise", size: 44) {
                    withAnimation(.smooth(duration: 0.25)) { model.resetLoudness() }
                }
                // A bookmark, filled once saved, until the measurement moves on (resume, then save again).
                RoundButton(symbol: model.loudnessIsSaved ? "bookmark.fill" : "bookmark", size: 44) {
                    withAnimation(.smooth(duration: 0.25)) { model.saveLoudnessEntry() }
                }
                .contentTransition(.symbolEffect(.replace))
                .disabled(!model.canSaveLoudness)
                .opacity(model.loudness?.integrated == nil ? 0.4 : 1)
                .accessibilityLabel(model.loudnessIsSaved ? "Saved" : "Save to History")
            }
            .padding(.top, 14)
        }
    }

    /// The small timeline with its zoom row (16 + 4 + 50).
    private static let timelineHeight: CGFloat = 70

    static let help = "LUFS is how loud something sounds, measured the way YouTube, Spotify and TV do. Press play and play your video or song from start to end, or drop an audio or video file on the card to measure all of it at once, and see if it lands on the target. Drag the target up or down to change it."

    private func verdict(_ r: LoudnessReading?, _ target: LoudnessTarget, _ goal: Double) -> String {
        guard let r else { return "" }
        guard r.integrated != nil else {
            return model.loudnessRunning ? L("Listening…") : L("No sound measured.")
        }
        // Just how long it's been: the number's colour and the target above say the rest.
        return Self.duration(r.seconds)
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
                Text(L(title)).font(.caption).foregroundStyle(.secondary)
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
    var symbolOffsetY: CGFloat = 0
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(prominent ? Theme.onAccent : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .offset(x: symbol == "play.fill" ? size * 0.03 : 0, y: symbolOffsetY)   // optically centre the triangle
                .frame(width: size, height: size)
                // Under the pointer: the grey ones a step lighter (like the boxes), the blue one brighter.
                .background(Circle().fill(prominent ? AnyShapeStyle(Theme.accent)
                                                    : AnyShapeStyle(Color.secondary.opacity(hovering ? 0.28 : 0.15))))
                .brightness(prominent && hovering ? 0.08 : 0)
                .scaleEffect(hovering ? 1.04 : 1)
                .animation(.smooth(duration: 0.3), value: hovering)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A menu inside the card: a heading with pop-up arrows rather than a pill, with a row-like box on hover.
private struct MenuLabel: View {
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    var chevron = true
    var dimmed = false   // a default choice reads grey, like the chevron
    var greyed = false   // locked and just tried: all of it grey
    var shakes: CGFloat = 0
    var locked = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            if chevron {   // leading, so the title lines up with the target below
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(greyed ? .secondary : .primary)
                    .padding(.trailing, 1)
            }
            if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .semibold)) }
            Text(title).foregroundStyle(dimmed || greyed ? .secondary : .primary)
            if let detail { Text(detail).foregroundStyle(.secondary) }
        }
        .modifier(Shake(amount: shakes))
        .font(.system(size: 15))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: LoudnessBox.height)
        .background { LoudnessBox(active: hovering && !locked) }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.2), value: hovering)
    }
}

/// A short side-to-side shake: "can't change this now".
struct Shake: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 5 * sin(amount * .pi * 4), y: 0))
    }
}

/// While a measurement is on screen its source and target are fixed (reset to change them). Trying
/// shakes the text and greys it for a moment.
@MainActor @Observable
final class Refusal {
    var shakes: CGFloat = 0
    var greyed = false
    private var work: DispatchWorkItem?

    func play() {
        withAnimation(.linear(duration: 0.4)) { shakes += 1 }
        withAnimation(.easeOut(duration: 0.2)) { greyed = true }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in withAnimation(.easeInOut(duration: 0.5)) { self?.greyed = false } }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }
}

/// The box behind the source and the target: always there, a step lighter under the pointer.
private struct LoudnessBox: View {
    static let height: CGFloat = 34
    let active: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(scheme == .dark ? (active ? 0.14 : 0.08) : (active ? 0.09 : 0.05)))
    }
}

/// The target, just its value: "−14 LUFS". Drag it up for louder, down for quieter, in whole LU (delivery
/// targets are whole numbers); the arrow puts −14 back. The box sits as far from the card's top as from its side.
private struct TargetValue: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false
    /// While dragging: the value under the hand, set when the drag ends.
    @State private var dragged: Double?
    @State private var dragStart: Double?
    @State private var cursorPushed = false
    @State private var refusal = Refusal()
    /// A drag that started while locked: refused once, not every step.
    @State private var refusedDrag = false

    /// Smaller, for the top row of the start card (between History and ?).
    var compact = false
    private var size: CGFloat { compact ? 12 : 15 }
    /// Never locked: the target only colours the readings (and is saved with them), so it can change
    /// mid-measurement.
    private let locked = false

    var body: some View {
        HStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                // In the top row: both words alike, medium like the "LUFS" under the big number, grey at rest, white under the
                // pointer and while dragging.
                Text(LoudnessTarget.format(dragged ?? model.targetLUFS))
                    .font(.system(size: size, weight: compact ? .medium : .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(compact ? .primary : lit ? .primary : .secondary)
                Text("LUFS").font(.system(size: size, weight: compact ? .medium : .regular))
                    .foregroundStyle(compact ? .primary : .secondary)
            }
            // In the top row, grey to white as a fade of one white, like the icons.
            .opacity(compact && !lit ? 0.6 : 1)
            .modifier(Shake(amount: refusal.shakes))
            .lineLimit(1)
            .padding(.horizontal, compact ? 8 : 14)
            .frame(maxWidth: .infinity, minHeight: compact ? 20 : LoudnessBox.height)
            // No outline at rest; white under the pointer, the accent while dragging.
            .background {
                RoundedRectangle(cornerRadius: compact ? 6 : 10, style: .continuous)
                    .strokeBorder(dragged != nil ? AnyShapeStyle(Theme.accent)
                                  : hovering ? AnyShapeStyle(Color.primary) : AnyShapeStyle(Color.clear),
                                  // As thin as the icons' strokes: thicker, the same grey read brighter.
                                  lineWidth: compact ? 1.1 : 1.5)
                    .animation(.easeOut(duration: 0.15), value: dragged != nil)
                    .animation(.smooth(duration: 0.3), value: hovering)
            }
            .contentShape(RoundedRectangle(cornerRadius: compact ? 6 : 10, style: .continuous))
            .onHover { inside in
                hovering = inside
                setCursor((inside && !locked) || dragged != nil)
            }
            .onChange(of: locked) { _, now in if now && dragged == nil { setCursor(false) } else if !now && hovering { setCursor(true) } }
            .gesture(drag)
            .simultaneousGesture(TapGesture().onEnded { if locked { refusal.play() } })
            .animation(.smooth(duration: 0.2), value: active)
            .animation(.smooth(duration: 0.3), value: lit)
            .accessibilityElement()
            .accessibilityLabel("Target")
            .accessibilityValue(model.loudnessTarget.value)
            .accessibilityAdjustableAction { direction in
                guard !locked else { return }
                let step: Double = direction == .increment ? 1 : -1
                model.setTargetLUFS(min(-1, max(-40, model.targetLUFS.rounded() + step)))
            }

            if !model.loudnessTarget.isDefault && !locked {
                Button {
                    withAnimation(.smooth(duration: 0.25)) { model.loudnessTarget = .social }
                } label: {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 15, weight: .semibold))
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(IconButton())
                .accessibilityLabel("Reset target to −14 LUFS")
                .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .animation(.smooth(duration: 0.25), value: model.loudnessTarget.isDefault)
        .animation(.smooth(duration: 0.25), value: locked)
        .onDisappear { setCursor(false) }
    }

    private var active: Bool { hovering || dragged != nil }
    /// White text: always on the big one; in the top row, under the pointer or while dragging.
    private var lit: Bool { compact ? active : !refusal.greyed }

    /// One LU per 8 points, between −40 and −1, with a detent on Force Touch trackpads at each.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { g in
                if locked {
                    if !refusedDrag { refusedDrag = true; refusal.play() }
                    return
                }
                let start = dragStart ?? model.targetLUFS.rounded()
                dragStart = start
                let v = min(-1, max(-40, (start - Double(g.translation.height) / 8).rounded()))
                if v != dragged {
                    if dragged != nil { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
                    withAnimation(.snappy(duration: 0.15)) { dragged = v }
                }
            }
            .onEnded { _ in
                refusedDrag = false
                if let dragged { withAnimation(.smooth(duration: 0.25)) { model.setTargetLUFS(dragged) } }
                dragged = nil
                dragStart = nil
                if !hovering { setCursor(false) }
            }
    }

    /// The up-down cursor over the number, so dragging is discoverable; never left pushed.
    private func setCursor(_ on: Bool) {
        guard on != cursorPushed else { return }
        on ? NSCursor.resizeUpDown.push() : NSCursor.pop()
        cursorPushed = on
    }
}

/// Takes a file dropped on the view. Left out of snapshots, where the drop view renders as a placeholder.
private struct FileDrop: ViewModifier {
    @Binding var targeted: Bool
    let enabled: Bool
    let drop: (URL) -> Void

    func body(content: Content) -> some View {
        if CommandLine.arguments.contains("--snapshot") {
            content
        } else {
            content.onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                guard enabled, let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in drop(url) }
                }
                return true
            }
        }
    }
}
