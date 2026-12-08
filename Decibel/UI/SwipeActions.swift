import AppKit
import SwiftUI

/// What a swipe uncovers: a button on the row's left (swipe right) or right (swipe left).
struct SwipeButton {
    let title: String
    let symbol: String
    /// nil: just the icon, no box behind it.
    let color: Color?
    /// A lone icon's colour once letting go would keep it open (grey until then); nil = grey throughout.
    var tint: Color? = nil
    /// The row goes with it (deleted, or hidden from view): it slides all the way off before `perform`.
    var slidesAway = false
    let perform: () -> Void
}

/// Swipe a row sideways, as in Mail: two fingers on the trackpad, or click and drag. Let go past halfway
/// to keep its button showing; swipe most of the way across to do it at once. Opening one row closes the
/// one open before (`open`).
struct Swipeable<ID: Hashable>: ViewModifier {
    let id: ID
    @Binding var open: ID?
    var leading: SwipeButton?
    var trailing: SwipeButton?
    var enabled = true
    /// How far past the row's edges its highlight reaches, so clipping the slide doesn't cut it off.
    var bleed: CGFloat = 0
    /// Snapshots: −1 opens it to the right-hand button, 1 to the left-hand one.
    var snapshotOpen: CGFloat = 0

    static var reveal: CGFloat { 52 }
    private static var fullSwipe: CGFloat { 0.6 }

    @State private var offset: CGFloat = 0
    @State private var base: CGFloat = 0
    /// Where the hand has taken it; `offset` follows it one to one up to the button, then ever more heavily.
    @State private var pulled: CGFloat = 0
    @State private var width: CGFloat = 300
    @State private var hovering = false
    @State private var swiping = false
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        ZStack {
            if offset < 0, let trailing {
                button(trailing, width: -offset).frame(maxWidth: .infinity, alignment: .trailing)
            } else if offset > 0, let leading {
                button(leading, width: offset).frame(maxWidth: .infinity, alignment: .leading)
            }
            content
                .padding(.horizontal, bleed)
                .offset(x: offset)
                // Where the row runs off the card's edge, it fades out rather than being cut off.
                .modifier(EdgeFade(offset: offset))
            // While open, a click on the row closes it rather than doing what the row does.
            if offset != 0, !swiping {
                Color.clear.contentShape(Rectangle())
                    .offset(x: offset)
                    .onTapGesture { close() }
            }
        }
        .clipped()
        .padding(.horizontal, -bleed)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .simultaneousGesture(drag, including: enabled ? .all : .subviews)
        .onHover { inside in
            hovering = inside
            if inside { watchScroll() } else if !swiping { unwatchScroll() }
        }
        .ownsSideSwipes(enabled && (leading != nil || trailing != nil))
        .onChange(of: open) { _, row in if row != id, offset != 0, !swiping { close() } }
        .onChange(of: enabled) { _, on in if !on, offset != 0 { close() } }
        .onDisappear { unwatchScroll() }
        .onAppear { if snapshotOpen != 0 { offset = snapshotOpen * Self.reveal } }
    }

    private func button(_ b: SwipeButton, width: CGFloat) -> some View {
        SwipeActionButton(title: b.title, symbol: b.symbol, color: b.color, tint: b.tint, width: width,
                          armed: width > Self.reveal / 2, interactive: !swiping) { run(b) }
            .padding(.horizontal, bleed)
    }

    private func run(_ b: SwipeButton) {
        if open == id { open = nil }
        if b.slidesAway {
            withAnimation(.smooth(duration: 0.2)) { offset = offset < 0 ? -width : width }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                withAnimation(.smooth(duration: 0.25)) {
                    b.perform()
                    offset = 0
                }
            }
        } else {
            withAnimation(.smooth(duration: 0.25)) { offset = 0 }
            b.perform()
        }
    }

    // MARK: Following the hand

    private var drag: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { g in
                guard abs(g.translation.width) > abs(g.translation.height) || swiping else { return }
                if !swiping { begin() }
                move(to: base + g.translation.width)
            }
            .onEnded { _ in if swiping { settle() } }
    }

    /// Two fingers on the trackpad. Only sideways scrolls are taken; up and down still scroll.
    private func watchScroll() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let take = MainActor.assumeIsolated { () -> Bool in
                handleScroll(phase: event.phase, momentum: event.momentumPhase,
                             dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                             inverted: event.isDirectionInvertedFromDevice)
            }
            return take ? nil : event
        }
    }

    private func unwatchScroll() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handleScroll(phase: NSEvent.Phase, momentum: NSEvent.Phase, dx: CGFloat, dy: CGFloat, inverted: Bool) -> Bool {
        if !momentum.isEmpty { return swiping || offset != 0 }   // the glide after lifting: ours to swallow
        if phase.contains(.began) {
            guard hovering, enabled, leading != nil || trailing != nil, abs(dx) > abs(dy) else { return false }
            begin()
            return true
        }
        guard swiping else { return false }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            settle()
            if !hovering { unwatchScroll() }
            return true
        }
        // Finger movement, whichever way "natural scrolling" is set: left is negative.
        move(to: pulled + (inverted ? dx : -dx))
        return true
    }

    private func begin() {
        swiping = true
        base = offset
        pulled = offset
        open = id
    }

    /// Only towards a side with a button; past the full width it gives a little, as a rubber band.
    /// Past the button it gets heavy, as a rubber band, and never goes much more than its width further.
    private func move(to x: CGFloat) {
        var x = x
        if trailing == nil { x = max(x, 0) }
        if leading == nil { x = min(x, 0) }
        pulled = x
        let beyond = abs(x) - Self.reveal
        guard beyond > 0 else { offset = x; return }
        let limit: CGFloat = 26
        let give = (1 - 1 / (beyond * 0.35 / limit + 1)) * limit
        offset = (Self.reveal + give) * (x < 0 ? -1 : 1)
    }

    private func settle() {
        swiping = false
        if abs(pulled) > width * Self.fullSwipe, let b = pulled < 0 ? trailing : leading {
            run(b)
        } else if abs(offset) > Self.reveal / 2 {
            withAnimation(.smooth(duration: 0.25)) { offset = offset < 0 ? -Self.reveal : Self.reveal }
            open = id
        } else {
            close()
        }
    }

    private func close() {
        withAnimation(.smooth(duration: 0.25)) { offset = 0 }
        if open == id { open = nil }
    }
}

/// The button a swipe uncovers. Grey while the swipe has only just begun; its colour once letting go would
/// keep it open, as Spotify does. Lit up under the pointer once it's standing still.
private struct SwipeActionButton: View {
    let title: String
    let symbol: String
    let color: Color?
    let tint: Color?
    let width: CGFloat
    let armed: Bool
    let interactive: Bool
    let perform: () -> Void
    @State private var hovering = false

    /// 0 to 1 over the first stretch of the swipe.
    private var appear: Double { min(max(Double(width - 10) / 30, 0), 1) }

    var body: some View {
        // Only once it has come to rest open, so passing under the pointer mid-swipe doesn't light it.
        let lit = hovering && interactive && armed && abs(width - Swipeable<Int>.reveal) < 2
        Button(action: perform) {
            ZStack {
                if let color {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(armed ? color : Color.primary.opacity(0.12))
                        .brightness(lit ? 0.08 : 0)
                }
                Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                    // Grey like card headings; white under the pointer once it's resting open.
                    // (A fade of one white rather than a swap of label colours, which steps.)
                    .foregroundStyle(color != nil && armed ? Color.white : Color.primary)
                    // Grows in with the swipe rather than popping in at a set width.
                    .scaleEffect((0.5 + 0.5 * appear) * (lit ? 1.1 : 1))
                    // Wiggles for as long as the pointer rests on it, as if it's ready to go.
                    .keyframeAnimator(initialValue: 0.0, repeating: lit) { icon, angle in
                        // Stopping a repeating animator leaves it wherever it was: once the pointer leaves,
                        // it eases back upright.
                        icon.rotationEffect(.degrees(lit ? angle : 0))
                            .animation(.smooth(duration: 0.2), value: lit)
                    } keyframes: { _ in
                        KeyframeTrack {
                            CubicKeyframe(-10, duration: 0.08)
                            CubicKeyframe(10, duration: 0.16)
                            CubicKeyframe(0, duration: 0.08)
                        }
                    }
                    .fixedSize()
                    .opacity(appear * (color != nil && armed || lit ? 1 : 0.6))
            }
            .animation(.easeOut(duration: 0.15), value: armed)
            .animation(.smooth(duration: 0.3), value: lit)
            .frame(width: max(width - 4, 0))
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
    }
}

// MARK: Swiping between the tabs

/// Places that use sideways swipes themselves (Average's weeks, Calibrate's headsets, a wheel, a row that
/// swipes open): while the pointer is over one, a swipe is theirs, not the tabs'.
@MainActor
enum SideSwipeZones {
    static var hovered: Set<UUID> = []
}

private struct OwnsSideSwipes: ViewModifier {
    let active: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside && active { SideSwipeZones.hovered.insert(id) } else { SideSwipeZones.hovered.remove(id) }
            }
            .onChange(of: active) { _, on in if !on { SideSwipeZones.hovered.remove(id) } }
            .onDisappear { SideSwipeZones.hovered.remove(id) }
    }
}

extension View {
    func ownsSideSwipes(_ active: Bool = true) -> some View { modifier(OwnsSideSwipes(active: active)) }
}

/// Two fingers sideways anywhere else on a tab goes to the next or previous tab, one per swipe.
@MainActor
final class TabSwiper {
    private var monitor: Any?
    private var travelled: CGFloat = 0
    /// nil = not decided yet this swipe; false = not ours (vertical, or it began over a zone).
    private var ours: Bool?
    private var switched = false
    /// The last wheel notch of a mouse; a spin goes one tab, the next one needs a short pause first.
    private var lastNotch = Date.distantPast

    func start(_ go: @escaping (Int) -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            if !event.hasPreciseScrollingDeltas {
                // A mouse: its sideways wheel (or Shift + wheel) anywhere, or the plain wheel over the tab bar.
                guard SideSwipeZones.hovered.isEmpty else { return event }
                let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
                let d: CGFloat
                if dx != 0, abs(dx) >= abs(dy) { d = dx } else if PanelTabs.pointerInside, dy != 0 { d = dy } else { return event }
                let now = Date()
                if now.timeIntervalSince(self.lastNotch) > 0.25 { go(d < 0 ? 1 : -1) }
                self.lastNotch = now
                return nil
            }
            if !event.momentumPhase.isEmpty { return self.ours == true ? nil : event }
            if event.phase.contains(.began) {
                self.travelled = 0
                self.switched = false
                self.ours = SideSwipeZones.hovered.isEmpty ? nil : false
            }
            guard self.ours != false else { return event }
            if self.ours == nil {
                let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
                if dx == 0 && dy == 0 { return event }
                self.ours = abs(dx) > abs(dy)
                if self.ours == false { return event }
            }
            self.travelled += event.scrollingDeltaX
            if !self.switched, abs(self.travelled) > 40 {
                self.switched = true
                go(self.travelled < 0 ? 1 : -1)   // the same way as Calibrate's headsets
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) { self.ours = nil }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        ours = nil
    }
}

/// Opaque, but for a soft edge on the side a swiped row slides off: as wide as it has gone, up to 36 pt, and
/// fainter the nearer the edge. Follows the slide frame by frame, also while it animates shut or away, so
/// the row never meets the edge with a hard cut.
private struct EdgeFade: ViewModifier, Animatable {
    var offset: CGFloat
    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    func body(content: Content) -> some View {
        let fade = min(abs(offset), 36)
        content.mask {
            HStack(spacing: 0) {
                if offset < 0 { ramp.frame(width: fade) }
                Color.black
                if offset > 0 { ramp.frame(width: fade).scaleEffect(x: -1) }
            }
        }
    }

    /// Clear at the edge, quickly gaining, then easing into full.
    private var ramp: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.25), location: 0.35),
            .init(color: .black.opacity(0.7), location: 0.7),
            .init(color: .black, location: 1),
        ], startPoint: .leading, endPoint: .trailing)
    }
}
