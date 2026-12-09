import Charts
import SwiftUI

/// The menu bar panel (Dropbox-sized popover). Its height follows the content.
struct PanelView: View {
    static let width: CGFloat = 360
    /// The content's height whenever it changes; the app sizes the popover to it.
    @MainActor static var onHeight: ((CGFloat) -> Void)?

    /// In the popover: fill the window, footer on its bottom edge. The window's edge and the footer then
    /// move as one while the window glides to a new height, instead of SwiftUI and AppKit each animating
    /// one of them on their own timing. Snapshots leave it off and get the panel at its own height.
    var fillsWindow = false

    @Environment(AppModel.self) private var model
    @State private var pagesHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var tabSwiper = TabSwiper()

    /// Same soft fade-and-scale as the popover opening.
    private static let pageTransition = AnyTransition.opacity.combined(with: .scale(scale: 0.96, anchor: .top))

    var body: some View {
        let panel = VStack(spacing: 0) {
            pages
                .fixedSize(horizontal: false, vertical: true)
                .onHeightChange { pagesHeight = $0; report() }
            Spacer(minLength: 0)
            VStack(spacing: 0) {
                Divider()
                FooterBar()
            }
            .onHeightChange { footerHeight = $0; report() }
        }
        .frame(width: Self.width)
        // No background of our own: the popover's material (arrow included) shows through as one surface.
        if fillsWindow { panel } else { panel.fixedSize(horizontal: false, vertical: true) }
    }

    /// The panel's own height (pages and footer), whatever the window is right now; the popover takes
    /// it (see AppDelegate).
    private func report() {
        guard pagesHeight > 0, footerHeight > 0 else { return }   // both measured, not half a panel
        Self.onHeight?(pagesHeight + footerHeight)
    }

    /// The tabs' shared space, for lining things up across them.
    static let tabsSpace = "tabs"

    private var pages: some View {
        ZStack(alignment: .top) {
            switch model.page {
            case .home, .loudness, .calibrate:
                // The tabs share the tab bar; only their content changes.
                VStack(spacing: 0) {
                    PanelTabs()
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .padding(.bottom, 2)
                    // All three stay laid out, so switching never resizes the panel; they crossfade
                    // with a short slide instead. The height is Hearing's, or what Loudness or
                    // Calibrate need at the least if that's more (few devices make Hearing short).
                    TabStack {
                        tab(HomePage(), index: 0)
                        tab(LoudnessTab(), index: 1)
                        tab(CalibratePage(), index: 2)
                    }
                    .animation(.smooth(duration: 0.3), value: model.page)
                    .coordinateSpace(name: PanelView.tabsSpace)
                }
                // Two fingers sideways: the next or previous tab.
                .onHover { inside in
                    if inside {
                        tabSwiper.start { step in
                            let tabs: [PanelPage] = [.home, .loudness, .calibrate]
                            let i = PanelTabs.index(of: model.page) + step
                            guard tabs.indices.contains(i) else { return }
                            withAnimation(.snappy(duration: 0.25)) { model.page = tabs[i] }
                        }
                    } else {
                        tabSwiper.stop()
                    }
                }
                .onDisappear { tabSwiper.stop() }
                .transition(Self.pageTransition)
            case .settings:
                SettingsPage()
                    .transition(Self.pageTransition)
            case .sync:
                SyncPage()
                    .transition(Self.pageTransition)
            case .loudnessHistory:
                LoudnessHistoryPage()
                    .transition(Self.pageTransition)
            case .loudnessEntry(let id):
                Group {
                    if let entry = model.loudnessHistory.first(where: { $0.id == id }) {
                        LoudnessEntryPage(entry: entry)
                    } else {
                        LoudnessHistoryPage()
                    }
                }
                .transition(Self.pageTransition)
            case .device(let uid):
                Group {
                    if let profile = model.profiles[uid] { DeviceEditPage(profile: profile) } else { HomePage() }
                }
                .transition(Self.pageTransition)
            }
        }
        .animation(.smooth(duration: 0.3), value: model.page)
    }
}

/// What the popover hosts: the panel, held to the window's top edge. The window takes the panel's new
/// height at once while the panel animates to it; the panel must neither be centred in the meantime
/// (it dropped by half the change, then slid back up) nor push the window around. A GeometryReader takes
/// exactly the window's size, unanimated, and lays the panel out from its top.
struct PanelRoot: View {
    static let space = "PanelRoot"

    var body: some View {
        GeometryReader { geo in
            PanelView(fillsWindow: true).frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        // The hosting view's own coordinates (SwiftUI's .global is the popover window's, which is inset
        // from it by the popover's edge and arrow): for placing AppKit menus under a button.
        .coordinateSpace(name: PanelRoot.space)
    }
}

extension PanelView {
    /// A tab's content: shown when selected, otherwise faded out and nudged towards its side of the bar.
    private func tab(_ content: some View, index: Int) -> some View {
        let current = PanelTabs.index(of: model.page)
        let selected = index == current
        let side: CGFloat = index < current ? -1 : 1
        return content
            // One piece: without this the parts that animate on their own (the live number, the range
            // pill) took the slide separately and trailed the rest of the page.
            .geometryGroup()
            .opacity(selected ? 1 : 0)
            .offset(x: selected ? 0 : side * 24)
            .allowsHitTesting(selected)
            .accessibilityHidden(!selected)
    }
}

private struct HeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private extension View {
    func onHeightChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
            .onPreferenceChange(HeightKey.self, perform: action)
    }
}

// MARK: - Home

/// A card being moved: where it was when picked up, how far the hand has taken it, where each card is.
@Observable
private final class CardDrag {
    var startY: CGFloat = 0
    var y: CGFloat = 0
    var lastY: CGFloat = 0
    /// Where the hand was at the last look, to tell which way it's going.
    var turnY: CGFloat = 0
    /// The top of the stack when the card was picked up (the cards move, the stack doesn't).
    var stackTop: CGFloat?
    var frames: [HomeCard: CGRect] = [:]
}

/// Keeps the card in the hand under it, wherever the layout has put it meanwhile.
private struct FollowHand: ViewModifier {
    let lifted: Bool
    /// Where the layout puts it in the current order, worked out ahead rather than measured afterwards,
    /// so a swap and the offset that keeps it under the hand land in the same frame.
    let slotY: CGFloat
    let drag: CardDrag

    func body(content: Content) -> some View {
        content.offset(y: lifted ? drag.startY + drag.y - slotY : 0)
    }
}

/// The Hearing page's cards, in the order the user has put them.
enum HomeCard: String, CaseIterable {
    case tiles, levels, devices

    private static let key = "homeCardOrder"

    static func savedOrder() -> [HomeCard] {
        let saved = (UserDefaults.standard.stringArray(forKey: key) ?? []).compactMap(HomeCard.init(rawValue:))
        return Set(saved) == Set(allCases) && saved.count == allCases.count ? saved : allCases
    }

    static func save(_ order: [HomeCard]) {
        UserDefaults.standard.set(order.map(\.rawValue), forKey: key)
    }
}

private struct HomePage: View {
    @Environment(AppModel.self) private var model
    @State private var order = HomeCard.savedOrder()
    /// The card being moved: where it was when it was picked up, and how far the hand has taken it since.
    @State private var dragging: HomeCard?
    /// What changes as the hand moves, kept out of this view so only the moving card redraws, not the page.
    @State private var drag = CardDrag()
    @State private var pressing: HomeCard?
    @State private var pressSpoiled = false
    @State private var pressTimer: Task<Void, Never>?
    @GestureState private var touching = false

    private static let space = "homeCards"

    var body: some View {
        VStack(spacing: 8) {
            // Only problems get a card. "Starting" lasts a moment and would make the panel jump.
            if model.captureState.needsAttention && !model.isSnapshot { CaptureStatusCard() }
            // Hold a card somewhere that isn't a control (its edge, its heading), then drag it up or down.
            ForEach(order, id: \.self) { card in
                let lifted = dragging == card
                view(for: card)
                    // While a card is moving, nothing on any card answers the pointer, not even with a hover.
                    .allowsHitTesting(dragging == nil)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { drag.frames[card] = $0 }
                    .scaleEffect(lifted ? 1.03 : 1)
                    // One shadow for the card as a whole, not one per thing on it.
                    .compositingGroup()
                    .shadow(color: .black.opacity(lifted ? 0.3 : 0), radius: 14, y: 6)
                    .modifier(FollowHand(lifted: lifted, slotY: lifted ? slotY(card) : 0, drag: drag))
                    .zIndex(lifted ? 1 : 0)
                    // The one in the hand follows it exactly; only the others glide out of its way.
                    .transaction(value: order) { if dragging == card { $0.animation = nil } }
                    // Reaches into the gaps around it, and between the two tiles, so they can be held too.
                    .contentShape(Rectangle().inset(by: -4))
                    // Below the card's own controls: a press on a button, a row or a bar is theirs, so the
                    // area that moves the card stops around them.
                    .gesture(reorder(card))
            }
        }
        .coordinateSpace(name: Self.space)
        // Moved on another Mac (synced).
        .onChange(of: model.settingsRevision) {
            let saved = HomeCard.savedOrder()
            if saved != order, dragging == nil { withAnimation(.smooth(duration: 0.3)) { order = saved } }
        }
        .onChange(of: touching) { _, now in if !now { finishPress() } }
        .padding(.horizontal, 12)
        .padding(.top, 12)   // same gap under the tab bar as Loudness and Calibrate
        .padding(.bottom, 12)
        .animation(.smooth(duration: 0.3), value: model.nowPlaying.track?.key)
    }

    @ViewBuilder
    private func view(for card: HomeCard) -> some View {
        switch card {
        case .tiles:
            // Device and player as two matching tiles, always: the layout never changes when music stops.
            // They move as one.
            HStack(alignment: .top, spacing: 8) {
                DeviceTile().frame(maxHeight: .infinity)
                NowPlayingTile().frame(maxHeight: .infinity)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .levels:
            LevelsCard(summary: model.summary, publishesHover: true)
        case .devices:
            DevicesCard()
        }
    }

    /// Pressed down along a card's edge (its margin, or the gap around it and between the two tiles), then
    /// dragged, or held still a moment to pick it up first. Inside the card everything works as before.
    private func reorder(_ card: HomeCard) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .onChanged { g in
                drag.lastY = g.translation.height
                if dragging == card {
                    drag.y = g.translation.height
                    moveIfPast(card)
                    return
                }
                guard dragging == nil else { return }
                if pressing == nil, !pressSpoiled {
                    guard let f = drag.frames[card], nearEdge(card, g.startLocation, in: f) else { pressSpoiled = true; return }
                    pressing = card
                    pressTimer?.cancel()
                    pressTimer = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(0.3))
                        guard !Task.isCancelled, pressing == card else { return }
                        lift(card)
                    }
                } else if pressing == card, hypot(g.translation.width, g.translation.height) > 4 {
                    // Pressed at the edge and moved off: no need to wait, it's picked up as it goes.
                    pressTimer?.cancel()
                    lift(card)
                    drag.y = g.translation.height
                    moveIfPast(card)
                }
            }
            // Resets by itself however the press ends, also when the system cancels it without an end.
            .updating($touching) { _, touching, _ in touching = true }
            .onEnded { _ in finishPress() }
    }

    /// The press is over: drop the card if one was up, and be ready for the next.
    private func finishPress() {
        pressTimer?.cancel()
        pressing = nil
        pressSpoiled = false
        guard dragging != nil else { return }
        withAnimation(.smooth(duration: 0.3)) {
            dragging = nil
            drag.y = 0
        }
        if !model.isSnapshot { HomeCard.save(order) }
    }

    private func lift(_ card: HomeCard) {
        drag.startY = drag.frames[card]?.minY ?? 0
        drag.y = drag.lastY
        drag.turnY = 0
        drag.stackTop = order.compactMap { drag.frames[$0]?.minY }.min()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        withAnimation(.smooth(duration: 0.2)) { dragging = card }
        if model.hoveredBucket != nil { model.hoveredBucket = nil }
    }

    /// Within 28 pt of the card's edge (or, for the tiles, of the gap between them): the margin and a little
    /// way in, such as a heading, but not the middle.
    private func nearEdge(_ card: HomeCard, _ p: CGPoint, in f: CGRect) -> Bool {
        let x = p.x - f.minX, y = p.y - f.minY, m: CGFloat = 28
        if x < m || y < m || x > f.width - m || y > f.height - m { return true }
        return card == .tiles && abs(x - f.width / 2) < 4 + m
    }

    /// The top of `card` in the stack as it's now ordered: the first card's top, plus the cards above it.
    private func slotY(_ card: HomeCard) -> CGFloat {
        var y = (dragging != nil ? drag.stackTop : nil) ?? order.compactMap { drag.frames[$0]?.minY }.min() ?? 0
        for c in order {
            if c == card { break }
            y += (drag.frames[c]?.height ?? 0) + 8
        }
        return y
    }

    /// Moving up, its top a little way into the card above (or moving down, its bottom into the card below):
    /// they trade places at once. Only in the direction the hand is going, and measured against where the
    /// cards are headed rather than where they are mid-animation, so a swap never undoes itself while you
    /// hesitate; it goes back only when you move back.
    private func moveIfPast(_ card: HomeCard) {
        guard let i = order.firstIndex(of: card), let f = drag.frames[card] else { return }
        let step = drag.y - drag.turnY
        let up = step < -1, down = step > 1
        guard up || down else { return }
        drag.turnY = drag.y
        let top = drag.startY + drag.y, bottom = top + f.height, into: CGFloat = 24
        var j: Int?
        if down, i + 1 < order.count {
            let next = order[i + 1]
            if bottom > slotY(next) + into { j = i + 1 }
        } else if up, i > 0 {
            let prev = order[i - 1]
            if top < slotY(prev) + (drag.frames[prev]?.height ?? 0) - into { j = i - 1 }
        }
        guard let j else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        withAnimation(.smooth(duration: 0.3)) { order.swapAt(i, j) }
    }
}

private struct CaptureStatusCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card {
            switch model.captureState {
            case .needsPermission:
                CardTitle(title: "Audio Access Needed", symbol: "lock.shield")
                Text("Decibel calculates how loud your Mac's sound output is, once per second. macOS asks before an app can read the system audio (**System Audio Recording Only**). Audio is never recorded or stored, and your screen is not captured.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Allow") { model.requestPermission() }.buttonStyle(.pill(.prominent, wide: true))
                    Button("Settings") { model.openPrivacySettings() }.buttonStyle(.pill(wide: true))
                    Button("Relaunch") { model.relaunch() }.buttonStyle(.pill(wide: true))
                }
            case .failed(let message):
                CardTitle(title: "Measuring Stopped", symbol: "exclamationmark.triangle")
                Text(message).font(.callout).foregroundStyle(.secondary)
                Button("Try Again") { model.startCapture() }.buttonStyle(.pill(.prominent, wide: true))
            case .starting, .running, .waiting:
                HStack { ProgressView().controlSize(.small); Text("Starting…").foregroundStyle(.secondary) }
            }
        }
    }
}

// MARK: Levels

/// Average level over time. On the home page it covers every device and the Devices list follows the
/// hovered bar; on a device page it shows just that device.
struct LevelsCard: View {
    @Environment(AppModel.self) private var model
    let summary: RangeSummary
    /// Share the hovered bar with the Devices list (home page only).
    var publishesHover = false
    /// The device the chart is about (its own page); nil = every device.
    var device: String? = nil
    @State private var selection: Date?
    /// Scrolling over the chart moves back and forth in time, like the Health app.
    @State private var scroller = PeriodScroller()
    /// Which way the last step went, so the chart slides in from the right side.
    @State private var lastStep = -1
    /// How far the chart follows the fingers during a sideways swipe.
    @State private var dragOffset: CGFloat = 0
    @State private var mouseDrag = false
    /// The bar that was hovered last; the others stay dimmed until their colour has risen back.
    @State private var dimmedExcept: Date?
    /// When the colour started rising back into the dimmed bars (nil = not rising). The level is worked
    /// out per frame from this, not animated by Charts, so hovering in and out fast can't leave a bar
    /// stuck half-coloured.
    @State private var restoreStart: Date?
    private static let restoreDuration = 0.45
    /// Press and hold a bar to delete it: it shakes slowly, a trash can fades in above it and a ring
    /// around it fills; let go before it's full and nothing happens. `held` is the bar, `holdBegan` when.
    @State private var held: Date?
    @State private var holdBegan = Date.distantPast
    /// The press that just deleted a bar (or was cancelled by moving) is spent until the button comes up.
    @State private var pressSpent = false
    private static let holdDuration = 4.0
    /// Any other click during a hold (a right-click, say) cancels it.
    @State private var holdInterrupt = RightClickWatcher()

    var body: some View {
        @Bindable var model = model
        let s = summary
        let range = model.range
        // The hovered day (or hour), also when nothing was played then; never one in the future.
        // The bar's start, not the pointer, must be past: today's bar is mostly still to come.
        let selectedStart: Date? = selection.flatMap { date in
            guard s.interval.contains(date), let start = Calendar.current.dateInterval(of: range.bucket, for: date)?.start,
                  start <= Date() else { return nil }
            return start
        }
        let selected = selectedStart.flatMap { start in s.buckets.first { $0.start == start } }
        let avg = selectedStart == nil ? s.avgDB : selected?.avgDB

        Card {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Average")
                        .font(Theme.cardHeading)
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(Format.db(avg))
                            .font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                        Text("dB").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                RangeTabs(range: $model.range)
            }
            HStack(spacing: 5) {
                if let avg {
                    Image(systemName: avg >= 80 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(avg >= 80 ? Theme.loud : Theme.safe)
                    Text(avg >= 80 ? "Loud" : "OK").fontWeight(.semibold)
                        .foregroundStyle(avg >= 80 ? Theme.loud : Theme.safe)
                    Text("·").foregroundStyle(.tertiary)
                }
                Text(Format.duration(selectedStart == nil ? s.seconds : selected?.seconds ?? 0))
                Text("·").foregroundStyle(.tertiary)
                Text(selectedStart.map { bucketLabel($0) } ?? Format.rangeLabel(range, s.interval))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, -6)

            TimelineView(.animation(paused: restoreStart == nil && held == nil)) { timeline in
            let level = colourLevel(at: timeline.date)
            let hold = held == nil ? 0 : min(1, timeline.date.timeIntervalSince(holdBegan) / Self.holdDuration)
            let shake = shakeOffset(at: timeline.date)
            Chart {
                ForEach(slots(s, range), id: \.self) { d in
                    BarMark(x: .value("Time", d, unit: range.bucket),
                            yStart: .value("Floor", 30), yEnd: .value("Top", 110),
                            width: .ratio(0.55))
                        .foregroundStyle(Theme.accent.opacity(0.08))
                        .cornerRadius(4)
                }
                ForEach(s.buckets) { b in
                    let full = max(38, min(b.avgDB, 110))
                    // While held, the bar drains to the floor, easing in and out; empty = deleted.
                    let top = held == b.start ? 30 + (full - 30) * (1 - Self.ease(hold)) : full
                    let dim = dimmedExcept != nil && dimmedExcept != b.start
                    let width: MarkDimension = range == .sixMonths || range == .year ? .automatic : .ratio(0.55)
                    let colour = b.avgDB >= 80 ? Theme.loud : Theme.accent
                    BarMark(x: .value("Time", b.start, unit: range.bucket),
                            yStart: .value("Floor", 30), yEnd: .value("Average", top), width: width)
                        .foregroundStyle(colour)
                        .opacity(dim ? 0.35 : 1)
                        .cornerRadius(4)
                        .offset(held == b.start ? shake : .zero)
                    // After hovering, full colour fills the dimmed bars from the bottom up.
                    BarMark(x: .value("Time", b.start, unit: range.bucket),
                            yStart: .value("Floor", 30), yEnd: .value("Colour", dim ? min(top, level) : 30),
                            width: width)
                        .foregroundStyle(colour)
                        .cornerRadius(4)
                        .offset(held == b.start ? shake : .zero)
                    // The bar being held fades to red over the first part of the hold.
                    if held == b.start {
                        BarMark(x: .value("Time", b.start, unit: range.bucket),
                                yStart: .value("Floor", 30), yEnd: .value("Average", top), width: width)
                            .foregroundStyle(Color.red)
                            .opacity(Self.ease(min(1, hold * 4)))
                            .cornerRadius(4)
                            .offset(shake)
                    }
                }
                RuleMark(y: .value("Limit", 80))
                    .foregroundStyle(Theme.loud.opacity(0.55))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .annotation(position: .top, alignment: .trailing, spacing: 1) {
                        Text("80").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.loud.opacity(0.8))
                    }
            }
            .chartXScale(domain: s.interval.start...s.interval.end)
            .chartYScale(domain: 30...110)
            .chartYAxis(.hidden)
            .chartXAxis { xAxis(range) }
            // Hover picks a bar anywhere in its column, down past the day letters to the card's edge.
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .padding(.bottom, -12)
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                guard let plot = proxy.plotFrame else { return }
                                selection = proxy.value(atX: point.x - geo[plot].origin.x, as: Date.self)
                            case .ended:
                                selection = nil
                            }
                        }
                        .gesture(holdGesture)
                    if let held, let b = s.buckets.first(where: { $0.start == held }),
                       let spot = trashSpot(b, range: range, proxy: proxy, geo: geo) {
                        HoldTrash(progress: hold, size: spot.size).position(spot.centre).allowsHitTesting(false)
                    }
                }
            }
            }
            .frame(height: 104)
            .overlay {
                if s.buckets.isEmpty {
                    Text(model.periodOffset == 0 ? "No listening yet" : "No listening")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .offset(x: dragOffset)
            .opacity(1 - min(0.4, abs(dragOffset) / 500))
            .id("\(range.rawValue)\(model.periodOffset)")
            .transition(.push(from: lastStep < 0 ? .leading : .trailing))
            // Clip the slide to the chart, but keep the 12 pt below it so hovering there still works.
            .padding(.bottom, 12).clipped().padding(.bottom, -12)
            .onDisappear {
                scroller.stop()
                endHold()
            }
        }
        // Swipes page anywhere on the card, not only over the bars.
        .onHover { inside in
            if inside { startScrolling() } else { scroller.stop() }
        }
        .ownsSideSwipes()
        .onChange(of: selection) {
            let start = selection.flatMap { date -> Date? in
                guard s.interval.contains(date),
                      let start = Calendar.current.dateInterval(of: range.bucket, for: date)?.start,
                      start <= Date() else { return nil }
                return start
            }
            if publishesHover, model.hoveredBucket != start {
                withAnimation(.snappy(duration: 0.2)) { model.hoveredBucket = start }
            }
            guard held == nil else { return }   // the bar being held stays picked out
            if let start {
                // Hovering: dim the others at once.
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { dimmedExcept = start; restoreStart = nil }
            } else {
                releaseDimming()
            }
        }
        // Leaving the card always lets go of the hovered day.
        .onHover { inside in if !inside { selection = nil } }
        .onChange(of: model.range) { selection = nil }
        .onDisappear { if publishesHover { model.hoveredBucket = nil } }
    }

    /// Turns scroll-wheel notches and sideways trackpad swipes into one-period steps (−1 back, +1 forward).
@MainActor
final class PeriodScroller {
    private var monitor: Any?
    private var dragging = false
    private var travelled: CGFloat = 0
    /// Sideways and up-down travel before the swipe is decided, so a slightly slanted start still counts.
    private var early = CGSize.zero
    /// The last few sideways deltas, to tell a flick from a slow drag that stops.
    private var recent: [CGFloat] = []
    private var lastWheelStep = Date.distantPast

    struct Handlers {
        /// Mouse-wheel notch: one step (−1 back, +1 forward).
        var step: (Int) -> Void
        /// Trackpad: the fingers' sideways travel so far.
        var drag: (CGFloat) -> Void
        /// Trackpad: fingers lifted after travelling this far, and where a flick would have carried them.
        var end: (CGFloat, CGFloat) -> Void
    }

    func start(_ handlers: Handlers) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handle(event, handlers)
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(_ event: NSEvent, _ h: Handlers) {
        if event.hasPreciseScrollingDeltas {
            // Trackpad / Magic Mouse: the chart follows the fingers; lifting them decides. Momentum is ignored.
            guard event.momentumPhase.isEmpty else { return }
            if event.phase.contains(.began) { travelled = 0; dragging = false; early = .zero; recent = [] }
            if event.phase.contains(.changed) {
                if !dragging {
                    // Mostly sideways takes over (a slanted start too); mostly up-down is left alone.
                    early.width += event.scrollingDeltaX
                    early.height += event.scrollingDeltaY
                    guard abs(early.width) > 3, abs(early.width) > abs(early.height) * 0.7 else { return }
                    dragging = true
                    travelled = early.width - event.scrollingDeltaX
                }
                travelled += event.scrollingDeltaX
                recent = Array((recent + [event.scrollingDeltaX]).suffix(3))
                h.drag(travelled)
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                if dragging { h.end(travelled, travelled + recent.reduce(0, +) * 4) }
                dragging = false
                travelled = 0
            }
        } else {
            // Mouse wheel: each notch is a step (up/left = back), with a short pause so one flick isn't five.
            let d = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
            guard d != 0, Date().timeIntervalSince(lastWheelStep) > 0.18 else { return }
            lastWheelStep = Date()
            h.step(d > 0 ? -1 : 1)
        }
    }
}

/// Empty "track" bars behind the data for the short ranges.
    private func startScrolling() {
        scroller.start(.init(step: { page($0) }, drag: { follow($0) }, end: { release($0, carried: $1) }))
    }

    /// The chart follows the fingers (right = the past), rubber-banding where there's nothing more to show.
    private func follow(_ travelled: CGFloat) {
        selection = nil
        dragOffset = model.canShiftPeriod(travelled > 0 ? -1 : 1) ? travelled : travelled * 0.25
    }

    /// Far enough, or flicked that way: page over. Otherwise spring back.
    private func release(_ travelled: CGFloat, carried: CGFloat) {
        let delta = travelled > 0 ? -1 : 1
        let flicked = abs(carried) > 60 && (carried > 0) == (travelled > 0) && abs(travelled) > 6
        if abs(travelled) > 24 || flicked, model.canShiftPeriod(delta) {
            page(delta)
        } else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragOffset = 0 }
        }
    }

    /// Moves one period and slides the chart in from that side, continuing from wherever the fingers left it.
    private func page(_ delta: Int) {
        guard model.canShiftPeriod(delta) else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragOffset = 0 }
            return
        }
        lastStep = delta
        selection = nil
        withAnimation(.smooth(duration: 0.35)) {
            model.shiftPeriod(delta)
            dragOffset = 0
        }
    }

    private func slots(_ s: RangeSummary, _ range: TimeRange) -> [Date] {
        guard [.day, .week, .month].contains(range) else { return [] }
        var out: [Date] = []
        var d = s.interval.start
        while d < s.interval.end, out.count < 40 {
            out.append(d)
            guard let next = Calendar.current.date(byAdding: range.bucket, value: 1, to: d) else { break }
            d = next
        }
        return out
    }

    private func bucketLabel(_ date: Date) -> String { Format.bucketLabel(date, range: model.range) }

    /// Where the returning colour has reached: 30 (bottom of the bars) to 110 (top), easing out.
    private func colourLevel(at date: Date) -> Double {
        guard let restoreStart else { return 30 }
        let p = min(1, max(0, date.timeIntervalSince(restoreStart) / Self.restoreDuration))
        return 30 + 80 * (1 - pow(1 - p, 3))
    }

    /// Press on a bar and keep holding: the hold starts at once and deletes when the ring is full. Moving
    /// off (more than a few points) or letting go cancels it.
    /// Pressing and dragging sideways (with a mouse) pages like a swipe instead.
    private var holdGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)   // global: the chart itself slides along
            .onChanged { value in
                let w = value.translation.width, h = value.translation.height
                if mouseDrag || (abs(w) > 6 && abs(w) > abs(h)) {
                    if !mouseDrag {
                        mouseDrag = true
                        endHold()
                        pressSpent = true
                    }
                    follow(w)
                    return
                }
                if held == nil {
                    guard !pressSpent else { return }
                    startHold()
                    if held == nil { pressSpent = true }   // not on a bar with listening
                } else if hypot(value.translation.width, value.translation.height) > 6 {
                    endHold()
                    pressSpent = true
                }
            }
            .onEnded { value in
                if mouseDrag {
                    mouseDrag = false
                    release(value.translation.width, carried: value.predictedEndTranslation.width)
                }
                endHold()
                pressSpent = false
            }
    }

    private func startHold() {
        guard let date = selection, summary.interval.contains(date),
              let start = Calendar.current.dateInterval(of: model.range.bucket, for: date)?.start, start <= Date(),
              let bucket = summary.buckets.first(where: { $0.start == start }) else { return }
        var t = Transaction(); t.disablesAnimations = true
        let began = Date()
        withTransaction(t) { held = start; holdBegan = began; dimmedExcept = start; restoreStart = nil }
        holdInterrupt.start { _ in
            endHold()
            pressSpent = true
            return true   // there's no right-click menu on the bars
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDuration) {
            guard held == start, holdBegan == began else { return }   // let go, or another hold since
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            delete(bucket)
            endHold()
            pressSpent = true
        }
    }

    private func endHold() {
        holdInterrupt.stop()
        guard held != nil else { return }
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { held = nil }
        if selection == nil { releaseDimming() }
    }

    /// Slow at the start and the end, quicker in the middle (a cubic ease-in-out).
    static func ease(_ p: Double) -> Double {
        p < 0.5 ? 4 * p * p * p : 1 - pow(-2 * p + 2, 3) / 2
    }

    /// A slow wobble that eases in over the first half second.
    private func shakeOffset(at date: Date) -> CGSize {
        guard held != nil else { return .zero }
        let elapsed = date.timeIntervalSince(holdBegan)
        let amount = min(1, elapsed / 0.5)
        let phase = elapsed * 2 * .pi * 2.4
        return CGSize(width: 0.8 * amount * sin(phase), height: 0.3 * amount * sin(phase + .pi / 2))
    }

    /// Inside the bar, near its bottom, sized to fit its width.
    private func trashSpot(_ b: Bucket, range: TimeRange, proxy: ChartProxy,
                           geo: GeometryProxy) -> (centre: CGPoint, size: CGFloat)? {
        guard let plotFrame = proxy.plotFrame,
              let interval = Calendar.current.dateInterval(of: range.bucket, for: b.start),
              let x0 = proxy.position(forX: interval.start), let x1 = proxy.position(forX: interval.end),
              let bottom = proxy.position(forY: 30.0) else { return nil }
        let plot = geo[plotFrame]
        let barWidth = (x1 - x0) * (range == .sixMonths || range == .year ? 0.7 : 0.55)
        let size = min(26, max(12, barWidth - 4))
        return (CGPoint(x: plot.minX + (x0 + x1) / 2, y: plot.minY + bottom - size / 2 - 4), size)
    }

    /// The colour rises back into the dimmed bars, then the dimming ends. Only this round's timer may end it.
    private func releaseDimming() {
        guard dimmedExcept != nil, restoreStart == nil else { return }
        var t = Transaction(); t.disablesAnimations = true
        let began = Date()
        withTransaction(t) { restoreStart = began }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDuration + 0.05) {
            guard restoreStart == began else { return }
            withTransaction(t) { dimmedExcept = nil; restoreStart = nil }
        }
    }

    private func delete(_ bucket: Bucket) {
        guard let interval = Calendar.current.dateInterval(of: model.range.bucket, for: bucket.start) else { return }
        withAnimation(.smooth(duration: 0.3)) { model.resetListening(in: interval, device: device) }
    }

    @AxisContentBuilder
    private func xAxis(_ range: TimeRange) -> some AxisContent {
        switch range {
        case .day:
            AxisMarks(values: .stride(by: .hour, count: 6)) { _ in
                AxisValueLabel(format: .dateTime.hour()).font(.system(size: 9, weight: .medium)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        case .week:
            AxisMarks(values: .stride(by: .day)) { _ in
                AxisValueLabel(format: .dateTime.weekday(.narrow), centered: true).font(.system(size: 9, weight: .medium)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        case .month:
            AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                AxisValueLabel(format: .dateTime.day()).font(.system(size: 9, weight: .medium)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        case .sixMonths, .year:
            AxisMarks(values: .stride(by: .month)) { _ in
                AxisValueLabel(format: .dateTime.month(.narrow), centered: true).font(.system(size: 9, weight: .medium)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        }
    }
}

/// Small pill tabs instead of a full-width segmented control. The pointer gets a soft grey pill;
/// next to the selected tab it grows out of the accent one (and shrinks back into it), apart from it
/// it fades in on its own. Each tab has its own pill, so moving across never drags one shape along.
private struct RangeTabs: View {
    @Binding var range: TimeRange
    @State private var frames: [TimeRange: CGRect] = [:]
    @State private var hovered: TimeRange?
    @Environment(\.colorScheme) private var scheme
    private static let space = "rangeTabs"

    var body: some View {
        let selected = frames[range]
        labels(.secondary, interactive: true)
            .background(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    ForEach(TimeRange.allCases) { r in
                        if let f = frames[r] {
                            let on = isHovered(r)
                            Self.pill(on ? merged(f, selected) : resting(f, selected))
                                .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.14 : 0.09))
                                .opacity(on ? 1 : 0)
                        }
                    }
                    if let selected { Self.pill(selected).foregroundStyle(Theme.accent) }
                }
            }
            // The same labels again, brighter under the hover pill and white under the accent one. They're
            // masked rather than recoloured, so the colour moves with the pills and never flickers.
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    labels(.primary, interactive: false)
                        .mask(alignment: .topLeading) {
                            ZStack(alignment: .topLeading) {
                                ForEach(TimeRange.allCases) { r in
                                    if let f = frames[r] { Self.pill(f).opacity(isHovered(r) ? 1 : 0) }
                                }
                            }
                        }
                    labels(Theme.onAccent, interactive: false)
                        .mask(alignment: .topLeading) { if let selected { Self.pill(selected) } }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .coordinateSpace(name: Self.space)
            .onPreferenceChange(RangeFrames.self) { frames = $0 }
            .padding(2)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))
            .animation(.snappy(duration: 0.25), value: range)
            .animation(.snappy(duration: 0.2), value: hovered)
    }

    private func labels(_ style: Color, interactive: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(TimeRange.allCases) { r in
                let label = Text(r.rawValue)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(style)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                if interactive {
                    label
                        .background(GeometryReader { g in
                            Color.clear.preference(key: RangeFrames.self, value: [r: g.frame(in: .named(Self.space))])
                        })
                        .contentShape(Capsule())
                        .onHover { inside in
                            if inside { hovered = r } else if hovered == r { hovered = nil }
                        }
                        .onTapGesture { withAnimation(.snappy(duration: 0.25)) { range = r } }
                        .accessibilityAddTraits(r == range ? [.isButton, .isSelected] : .isButton)
                } else {
                    label
                }
            }
        }
    }

    private func isHovered(_ r: TimeRange) -> Bool { hovered == r && r != range }

    private func adjacent(_ a: CGRect, _ b: CGRect?) -> Bool {
        guard let b else { return false }
        return abs(a.maxX - b.minX) < 1 || abs(b.maxX - a.minX) < 1
    }

    /// Next to the selected tab, the hover pill reaches under the accent one so the two read as one shape.
    private func merged(_ hover: CGRect, _ selected: CGRect?) -> CGRect {
        guard let selected, adjacent(hover, selected) else { return hover }
        return hover.union(selected)
    }

    /// Where a tab's hover pill waits: tucked under the accent pill when it's a neighbour (so it grows
    /// out of it), otherwise on its own tab (so it just fades).
    private func resting(_ hover: CGRect, _ selected: CGRect?) -> CGRect {
        guard let selected, adjacent(hover, selected) else { return hover }
        return selected
    }

    private static func pill(_ rect: CGRect) -> some View {
        Capsule()
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
    }
}

private struct RangeFrames: PreferenceKey {
    static let defaultValue: [TimeRange: CGRect] = [:]
    static func reduce(value: inout [TimeRange: CGRect], nextValue: () -> [TimeRange: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

// MARK: Devices

private struct DevicesCard: View {
    @Environment(AppModel.self) private var model
    @State private var showHidden = false
    @State private var toggleHovered = false
    @Environment(\.colorScheme) private var scheme
    /// Hidden rows fade in after the panel has grown, and out before it shrinks, so it never bounces.
    @State private var hiddenFade = 1.0
    /// The row under the pointer, and the one whose menu is open (it gets a soft highlight).
    @State private var hoveredRow: String?
    @State private var menuRow: String?
    /// How wide each row's right side (dB, time, ›) is: the hover divider sits left of the widest, so it
    /// lines up through every row.
    /// The row whose right side is under the pointer: its › takes the accent colour, the way to its page.
    @State private var infoRow: String?
    @State private var rightClicks = RightClickWatcher()
    /// The row whose name is being edited in place.
    @State private var renaming: String?
    /// The row swiped open, if any.
    @State private var openRow: String? =
        CommandLine.arguments.contains("--snapshot") && CommandLine.arguments.contains("swiped") ? "" : nil

    var body: some View {
        let periodUsage = model.summary.devices
        // While a bar in the chart is hovered, the numbers are that bar's; the order stays the period's.
        let hovered = model.hoveredBucket
        let usage = hovered.map { model.summary.bucketDevices[$0] ?? [:] } ?? periodUsage
        // Every device you've listened on, plus the one playing now; numbers are for the range shown.
        // Order: in use, then connected, then the rest; most listened first within each group.
        let rank = { (p: DeviceProfile) -> Int in
            p.uid == model.device?.uid ? 0 : model.connectedUIDs.contains(p.uid) || model.canSwitch(to: p.uid) ? 1 : 2
        }
        let listed = model.profiles.values
            .filter { periodUsage[$0.uid] != nil || model.devicesEverUsed.contains($0.uid) || $0.uid == model.device?.uid
                || model.pairedBluetooth.contains($0.uid) }
        // Hidden ones only while asked for, or while in use.
        let hiddenCount = listed.filter { $0.hidden && $0.uid != model.device?.uid }.count
        let rows = listed
            .filter { !$0.hidden || showHidden || $0.uid == model.device?.uid }
            .sorted {
                (rank($1), periodUsage[$0.uid]?.seconds ?? 0, $1.displayName)
                    > (rank($0), periodUsage[$1.uid]?.seconds ?? 0, $0.displayName)
            }

        Card {
            HStack(spacing: 4) {
                Text("Devices")
                if let hovered {
                    Text("·").foregroundStyle(.tertiary)
                    Text(Format.bucketLabel(hovered, range: model.range)).foregroundStyle(Theme.accent)
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 8)
                ScanButton()
            }
            .font(Theme.cardHeading).foregroundStyle(.secondary)
            // Rows touch, 32 pt each, like the Sound menu's; the hover highlight is the gap between them.
            VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.uid) { index, p in
                let fades = p.hidden && p.uid != model.device?.uid
                Group {
                    // Like the Sound menu: click a device to play through it. Bluetooth ones also connect
                    // (paired, not connected) and disconnect (the one playing). Only the ⓘ opens its page;
                    // a row that can't do any of that still lights up under the pointer, like the rest.
                    Button {
                        guard renaming != p.uid else { return }   // a click in its own name field
                        // Any other row stops a connection still being tried (clicked the wrong one).
                        if let trying = model.bluetoothConnecting, trying != p.uid { model.cancelBluetoothConnect() }
                        if switchable(p) { useOutput(p) }
                        else if model.canConnect(p.uid) || model.bluetoothConnecting == p.uid { model.connectBluetooth(p.uid) }
                        else if model.canDisconnect(p.uid) { model.disconnectBluetooth(p.uid) }
                    } label: {
                        row(p, usage: usage[p.uid], hovered: hovered, dimmed: rank(p) == 2 || p.hidden)
                    }
                    .buttonStyle(.plain)
                    .background {
                        highlight.opacity(menuRow == p.uid || hoveredRow == p.uid ? 1 : 0)
                    }
                    .animation(.smooth(duration: 0.3), value: hoveredRow)
                    .onHover { inside in
                        if inside { hoveredRow = p.uid } else if hoveredRow == p.uid { hoveredRow = nil }
                    }
                    .accessibilityAction(named: L("Rename")) { renaming = p.uid }
                    .accessibilityAction(named: p.hidden ? L("Unhide") : L("Hide")) { model.setHidden(p.uid, !p.hidden) }
                    .accessibilityAction(named: L("Remove")) { confirmRemove(p) }
                }
                // As in Mail: swipe right to hide (or unhide), left to remove. Not the device in use.
                .modifier(Swipeable(
                    id: p.uid, open: $openRow,
                    leading: inUse(p) && !p.hidden ? nil : SwipeButton(
                        title: p.hidden ? L("Unhide") : L("Hide"), symbol: p.hidden ? "eye.fill" : "eye.slash.fill",
                        color: nil, slidesAway: !p.hidden && !showHidden) {
                            model.setHidden(p.uid, !p.hidden)
                        },
                    trailing: inUse(p) ? nil : SwipeButton(title: L("Remove"), symbol: "trash.fill", color: nil) {
                        confirmRemove(p)
                    },
                    bleed: 9,
                    snapshotOpen: openRow == "" && index == 1 ? -1 : 0))
                .opacity(fades ? hiddenFade : 1)
            }
            }
            // Found by the scan button: a click pairs and connects.
            let nearby = model.nearbyBluetooth.filter { model.profiles[$0.uid] == nil }
            if !nearby.isEmpty {
            VStack(spacing: 0) {
                ForEach(nearby) { n in
                    Button { model.pairBluetooth(n) } label: {
                        HStack(spacing: 9) {
                            OutputIcon(profile: DeviceProfile.automatic(for: n.output))
                            Text(n.name).font(.system(size: 13)).lineLimit(1)
                            Spacer()
                        }
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                        .opacity(model.bluetoothConnecting == n.uid ? 1 : 0.45)
                        .animation(.easeOut(duration: 0.2), value: model.bluetoothConnecting)
                    }
                    .buttonStyle(.plain)
                    .background { highlight.opacity(hoveredRow == n.uid ? 1 : 0) }
                    .animation(.smooth(duration: 0.3), value: hoveredRow)
                    .onHover { inside in
                        if inside { hoveredRow = n.uid } else if hoveredRow == n.uid { hoveredRow = nil }
                    }
                    // Right: never list it again. Left: off the list for now (a new scan may find it).
                    .modifier(Swipeable(
                        id: n.uid, open: $openRow,
                        leading: SwipeButton(title: L("Hide"), symbol: "eye.slash.fill", color: nil, slidesAway: true) {
                            model.dismissNearby(n, forever: true)
                        },
                        trailing: SwipeButton(title: L("Remove"), symbol: "trash.fill", color: nil, slidesAway: true) {
                            model.dismissNearby(n, forever: false)
                        },
                        bleed: 9))
                    .transition(.opacity)
                }
            }
            .animation(.smooth(duration: 0.3), value: model.nearbyBluetooth)
            }
            if hiddenCount > 0 {
                hiddenToggle(hiddenCount)
                    .frame(maxWidth: .infinity)
            }
        }
        .onHover { inside in
            if inside { rightClicks.start { openMenu($0) } } else { rightClicks.stop() }
        }
        .onDisappear { rightClicks.stop() }
        // Hidden devices fold away again once you leave Hearing, so it's as you left it set, not as you peeked.
        .onChange(of: model.page) { _, page in
            // Folded the way "Hide" folds them, in step with the slide to the other tab, so the panel
            // shrinks smoothly rather than jumping.
            if page != .home && showHidden {
                withAnimation(.smooth(duration: 0.3)) { showHidden = false }
            }
        }
    }

    /// "Show 2 hidden" / "Hide 2 hidden", under a divider like the rows above it.
    private func hiddenToggle(_ count: Int) -> some View {
        Button {
            var t = Transaction(); t.disablesAnimations = true
            if showHidden {
                // Hiding: the rows fade out, then the rows below slide up over them (the window follows
                // once they're there).
                withAnimation(.easeIn(duration: 0.15)) { hiddenFade = 0 } completion: {
                    withAnimation(.smooth(duration: 0.35)) { showHidden = false } completion: {
                        withTransaction(t) { hiddenFade = 1 }
                    }
                }
            } else {
                // The rows below slide down to make room while the hidden ones fade in.
                withTransaction(t) { hiddenFade = 0 }
                withAnimation(.smooth(duration: 0.35)) { showHidden = true }
                withAnimation(.easeOut(duration: 0.35).delay(0.12)) { hiddenFade = 1 }
            }
        } label: {
            Text("\(showHidden ? L("Hide") : L("Show")) \(count) hidden")
                .contentTransition(.identity)   // one label sliding with the rows, not two crossfading
                .foregroundStyle(Theme.accent)
                .opacity(toggleHovered ? 0.7 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { toggleHovered = $0 }
        .animation(.smooth(duration: 0.3), value: toggleHovered)
        .font(.system(size: 12, weight: .medium))
    }

    private func row(_ p: DeviceProfile, usage u: DeviceUsage?, hovered: Date?, dimmed: Bool) -> some View {
        // A hidden or unconnected row is faint, all but its ⓘ under the pointer, which turns fully white.
        let faint: Double = dimmed && model.bluetoothConnecting != p.uid ? 0.45 : 1
        return HStack(spacing: 9) {
            HStack(spacing: 9) {
            OutputIcon(profile: p)
            VStack(alignment: .leading, spacing: 0) {
                if renaming == p.uid {
                    RenameField(current: p.displayName, commit: { model.rename(p.uid, to: $0) }, done: { renaming = nil })
                } else {
                    Text(p.displayName).font(.system(size: 13)).lineLimit(1)   // the Sound menu's 13 pt regular
                        .foregroundStyle(Color.primary.opacity(0.95))   // softened a touch; still reads as connected
                }
                // Just the name: playing, connected or not is the icon's colour (blue, grey, faint).
            }
            }
            .opacity(faint)
            Spacer()
            HStack(spacing: 10) {
            if let u {
                VStack(alignment: .trailing, spacing: 0) {
                    Text("\(Format.db(u.avgDB)) dB")
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .foregroundStyle(u.avgDB >= 80 ? Theme.loud : .primary)
                        .contentTransition(.numericText(value: u.avgDB))
                    Text(Format.duration(u.seconds)).font(.caption).foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: u.seconds))
                }
                .opacity(faint)
            }
            // Like Apple's ⓘ: the way to the device's page, on its own, so the rest of the row is free
            // to play through, connect or disconnect it, and the name can run long.
            Image(systemName: "info.circle")
                .font(.system(size: 15))
                // Like every icon: grey, fading to white under the pointer.
                .foregroundStyle(Color.primary)
                .opacity(infoRow == p.uid ? 1 : 0.6 * faint)
                .animation(.smooth(duration: 0.3), value: infoRow == p.uid)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .onHover { inside in
                    if inside { infoRow = p.uid } else if infoRow == p.uid { infoRow = nil }
                }
                .highPriorityGesture(TapGesture().onEnded { model.page = .device(p.uid) })
                .accessibilityLabel("Details")
                .accessibilityAddTraits(.isButton)
            }
        }
        .frame(minHeight: 32)
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.2), value: model.bluetoothConnecting)
    }

    private func inUse(_ p: DeviceProfile) -> Bool { p.uid == model.device?.uid }

    /// Connected and not the one playing: a click plays through it.
    private func switchable(_ p: DeviceProfile) -> Bool { model.canSwitch(to: p.uid) }

    /// The left part does something of its own: plays through it, or connects or disconnects it.
    private func clickable(_ p: DeviceProfile) -> Bool {
        switchable(p) || model.canConnect(p.uid) || model.canDisconnect(p.uid)
    }

    private func useOutput(_ p: DeviceProfile) {
        _ = model.useOutput(p.uid)
    }

    /// The hover highlight: a soft grey like the tabs' hover pill, as tall as the row and 9 pt either side,
    /// measured off the Sound menu.
    private var highlight: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.09))
            .padding(.horizontal, -9)
    }

    /// Right-click a device: rename, hide, remove (in red). The device in use can't be hidden or removed
    /// (it's right there). The row keeps its ring while the menu, or the "are you sure" after it, is open.
    private func openMenu(_ event: NSEvent) -> Bool {
        guard let uid = hoveredRow, let p = model.profiles[uid] else { return false }
        let inUse = p.uid == model.device?.uid
        var items: [PopupMenu.Item] = []
        items.append(.init(L("Rename")) { renaming = uid })
        items.append(.init(p.hidden ? L("Unhide") : L("Hide"), enabled: !(inUse && !p.hidden)) {
            withAnimation(.smooth(duration: 0.25)) { model.setHidden(p.uid, !p.hidden) }
        })
        items.append(.init(L("Remove"), destructive: true, enabled: !inUse) { confirmRemove(p) })
        menuRow = uid
        DispatchQueue.main.async {   // draw the ring before the menu opens
            PopupMenu.show(items, for: event)
            menuRow = nil
        }
        return true
    }

    private func confirmRemove(_ p: DeviceProfile) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Remove “%@”?", p.displayName)
        alert.informativeText = L("Decibel forgets this device and deletes its listening history. This can't be undone. To keep its history, hide it instead.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Remove")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        withAnimation(.smooth(duration: 0.25)) { model.remove(p.uid) }
    }
}

/// Top right of Devices: looks for headphones and speakers nearby (in pairing mode) and lists them at the
/// bottom.
private struct ScanButton: View {
    @Environment(AppModel.self) private var model
    @State private var blink = false

    var body: some View {
        Button { model.scanBluetooth() } label: {
            // A plus, as in "add a device" (radio waves read as a hotspot); it breathes while it looks.
            // While looking it blinks between the accent and white (a pulse would fade it to grey).
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .semibold))
                .overlay {
                    if model.bluetoothScanning {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .opacity(blink ? 1 : 0)
                            .onAppear {
                                blink = false
                                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { blink = true }
                            }
                            .onDisappear { blink = false }
                            .transition(.identity)
                    }
                }
                .frame(width: 22, height: 14)   // no taller than the heading beside it
                .contentShape(Rectangle())
        }
        .buttonStyle(IconButton(active: model.bluetoothScanning))
        .accessibilityLabel(model.bluetoothScanning ? L("Stop looking") : L("Look for devices"))
    }
}

// MARK: Footer

private struct FooterBar: View {
    @Environment(AppModel.self) private var model
    /// Off on the Settings page itself.
    var showsSettings = true

    var body: some View {
        HStack(spacing: 8) {
            FooterStatus()
            Spacer()
            if model.isSnapshot {
                // ImageRenderer can't draw AppKit-backed buttons and menus.
                FooterIcon(symbol: "pin", color: .secondary, size: 13).rotationEffect(.degrees(45))
                if showsSettings { FooterIcon(symbol: "gearshape", color: .secondary, size: 16) }
            } else {
                controls
            }
        }
        // One height whatever it shows: the Install pill is taller than the text and gear, and reaches into
        // the padding rather than making the footer (and the panel) taller.
        .frame(height: 22)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var controls: some View {
        SyncActivityIcon()
        PinButton()
        if showsSettings { settingsButton }
    }

    private var settingsButton: some View { SettingsGear() }
}

/// Turning while something goes to or comes from another Mac; gone otherwise. A click opens Sync.
private struct SyncActivityIcon: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let busy = !model.syncBusy.isEmpty
        Button {
            withAnimation(.smooth(duration: 0.3)) { model.page = .sync }
        } label: {
            TimelineView(.animation(paused: !busy)) { context in
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .regular))
                    .rotationEffect(.degrees(busy ? context.date.timeIntervalSinceReferenceDate * 180 : 0))
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(IconButton(active: false))
        .opacity(busy ? 1 : 0)
        .allowsHitTesting(busy)
        .animation(.smooth(duration: 0.3), value: busy)
        .accessibilityLabel(L("Syncing"))
        .accessibilityHidden(!busy)
    }
}

/// Always there: grey, it lets the panel close on clicks elsewhere; in the accent, it's pinned open. A
/// click (or holding the pin key, Control unless changed in Settings) switches.
private struct PinButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let pinned = model.panelPinned
        Button {
            withAnimation(.smooth(duration: 0.25)) { model.panelPinned.toggle() }
        } label: {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 13, weight: .regular))
                .rotationEffect(.degrees(45))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(IconButton(active: pinned))
        .accessibilityLabel(pinned ? L("Unpin") : L("Keep open"))
    }
}

/// The footer's gear: grey like the version beside it, white under the pointer, and a quick turn when
/// clicked before Settings slides in.
private struct SettingsGear: View {
    @Environment(AppModel.self) private var model
    @State private var turn: Double = 0

    var body: some View {
        Button {
            // A quick turn alongside the page change, never ahead of it.
            withAnimation(.easeOut(duration: 0.3)) { turn += 90 }
            // On Settings it takes you back, like the back arrow.
            if model.page == .settings { model.goBack(); return }
            if model.page == .sync { model.page = .settings; return }
            model.backPage = model.page   // Back from Settings returns here (a device, the Loudness tab)
            model.page = .settings
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 16, weight: .regular))
                .frame(width: 22, height: 22)
                .rotationEffect(.degrees(turn))
                .contentShape(Rectangle())
        }
        // Like every icon: grey, white under the pointer, the accent pressed (and while Settings is open).
        .buttonStyle(IconButton(active: model.page == .settings || model.page == .sync))
        .keyboardShortcut(",", modifiers: .command)
        .accessibilityLabel("Settings")
    }
}

/// Same size and frame for every footer icon, so they share one baseline.
struct FooterIcon: View {
    let symbol: String
    var color: Color? = nil
    /// Optical sizes: a closed ring reads larger than a toothed gear at the same point size.
    var size: CGFloat = 15

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .regular))
            .foregroundStyle(color ?? .primary)
            .frame(width: 22, height: 22)
    }
}

/// Measuring state, or what the updater is doing while it's busy.
private struct FooterStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let updater = model.updater
        HStack(spacing: 6) {
            switch updater.state {
            case .checking:
                Text("Checking for updates…").foregroundStyle(.secondary)
            case .upToDate:
                // Quiet, like the plain version line it stands in for.
                Text("Decibel \(Updater.displayVersion(updater.currentVersion)) is up to date").foregroundStyle(.secondary)
            case .available(let version):
                // Just the text and Install: an icon as well said the same thing three times.
                Text("Version \(Updater.displayVersion(version)) available")
                    .foregroundStyle(model.page == .settings ? .secondary : .primary)
                // On Settings the Update button itself has become Install; one is enough.
                if model.page != .settings {
                    Button("Install") { install() }.buttonStyle(.pill(.prominent))
                }
            case .installing:
                ProgressView().controlSize(.small)
                Text("Installing update…").foregroundStyle(.secondary)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.loud)
                Text(message).lineLimit(1).foregroundStyle(.secondary)
            case .idle:
                switch model.captureState {
                case .running, .waiting, .starting:
                    // Just the version; the footer only speaks up when something needs attention.
                    Text("Decibel \(Updater.displayVersion(updater.currentVersion))").foregroundStyle(.secondary)
                default:
                    Image(systemName: "pause.circle.fill").foregroundStyle(.secondary)
                    Text("Not measuring")
                }
            }
        }
        .font(.callout.weight(.medium))
    }

    private func install() {
        Task { await model.updater.install(beforeQuit: { model.flush() }) }
    }
}

// MARK: Right-click menus

/// Right-clicks (and Control-clicks) while the pointer is over a view. The handler returns true when it
/// took the click (it opens its own menu), so nothing else sees it.
@MainActor
final class RightClickWatcher {
    private var monitor: Any?

    func start(_ handler: @escaping (NSEvent) -> Bool) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control) else { return event }
            return handler(event) ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// A local event monitor that can be started and stopped; the handler returns the event, or nil to swallow it.
@MainActor
final class EventWatcher {
    private var monitor: Any?

    func start(_ mask: NSEvent.EventTypeMask, _ handler: @escaping (NSEvent) -> NSEvent?) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler)
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// AppKit context menus, for what SwiftUI's can't do: destructive items in red, and knowing exactly when
/// the menu is open (`show` returns once it has closed and the chosen item has run).
@MainActor
enum PopupMenu {
    struct Item {
        let title: String
        var symbol: String? = nil
        var destructive = false
        var enabled = true
        let action: () -> Void

        init(_ title: String, symbol: String? = nil, destructive: Bool = false, enabled: Bool = true,
             action: @escaping () -> Void) {
            self.title = title
            self.symbol = symbol
            self.destructive = destructive
            self.enabled = enabled
            self.action = action
        }
    }

    /// `at`: where the menu's top left goes, in window coordinates; nil = at the pointer.
    static func show(_ items: [Item], for event: NSEvent, at anchor: NSPoint? = nil) {
        guard let view = event.window?.contentView else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let target = Target()
        for (index, item) in items.enumerated() {
            let entry = NSMenuItem(title: item.title, action: #selector(Target.choose(_:)), keyEquivalent: "")
            entry.target = target
            entry.tag = index
            entry.isEnabled = item.enabled
            if let symbol = item.symbol {
                let config = NSImage.SymbolConfiguration(paletteColors: [item.destructive ? .systemRed : .labelColor])
                entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config)
            }
            if item.destructive {
                entry.attributedTitle = NSAttributedString(string: item.title, attributes: [
                    .foregroundColor: item.enabled ? NSColor.systemRed : NSColor.systemRed.withAlphaComponent(0.4),
                    .font: NSFont.menuFont(ofSize: 0),
                ])
            }
            menu.addItem(entry)
        }
        if let anchor {
            menu.popUp(positioning: nil, at: view.convert(anchor, from: nil), in: view)
        } else {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
        // Run the choice after the menu has gone, so an alert it opens doesn't sit on top of the menu.
        if let chosen = target.chosen { items[chosen].action() }
    }

    private final class Target: NSObject {
        var chosen: Int?
        @objc func choose(_ sender: NSMenuItem) { chosen = sender.tag }
    }
}

/// The trash can in a bar being held: white on the bar as it turns red, fading in as it starts to drain.
private struct HoldTrash: View {
    let progress: Double
    let size: CGFloat

    var body: some View {
        let appear = min(1, progress * Self.fadeShare)
        Image(systemName: "trash.fill")
            .font(.system(size: size * 0.7, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .opacity(appear)
            .scaleEffect(0.85 + 0.15 * appear)
    }

    /// Fully there after the first 12 % of the hold.
    private static let fadeShare = 8.0
}

/// A device row's icon, as in the Sound menu: a flat circle, blue for the output playing now, grey for
/// the others.
struct OutputIcon: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    let profile: DeviceProfile
    /// 26 in the list; the device page's is bigger.
    var size: CGFloat = 26
    /// While connecting, a lighter grey fades in and out over the icon.
    @State private var lit = false

    var body: some View {
        let inUse = profile.uid == model.device?.uid
        let connecting = model.bluetoothConnecting == profile.uid
        Image(systemName: profile.symbol)
            .font(.system(size: size / 2, weight: .semibold))
            .foregroundStyle(inUse ? AnyShapeStyle(Theme.onAccent) : AnyShapeStyle(.secondary))
            .contentTransition(.symbolEffect(.replace))
            .frame(width: size, height: size)
            .background {
                Circle().fill(inUse ? AnyShapeStyle(Theme.accent)
                                    : AnyShapeStyle(Color.primary.opacity(scheme == .dark ? 0.14 : 0.08)))
            }
            .overlay {
                if connecting {
                    Image(systemName: profile.symbol)
                        .font(.system(size: size / 2, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: size, height: size)
                        .background(Circle().fill(Color.primary.opacity(scheme == .dark ? 0.32 : 0.2)))
                        .opacity(lit ? 1 : 0)
                        .onAppear {
                            lit = false
                            withAnimation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)) { lit = true }
                        }
                        .onDisappear { lit = false }
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: inUse)
            .animation(.easeOut(duration: 0.2), value: connecting)
            .accessibilityHidden(true)
    }
}

/// The tabs, on top of each other. Tall enough for each one's own content (Hearing's list, Calibrate's
/// two cards), and each fills that height: Hearing from the top, the others stretching into it.
private struct TabStack: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? PanelView.width
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (i, sub) in subviews.enumerated() {
            // Hearing keeps its own height (it's the list; nothing to stretch); the others fill.
            let height = i == 0 ? sub.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
                                : bounds.height
            sub.place(at: bounds.origin, anchor: .topLeading,
                      proposal: ProposedViewSize(width: bounds.width, height: height))
        }
    }
}
