import AppKit
import SwiftUI

/// A wheel for picking a value in fixed steps: tick marks on a drum that turns under a fixed marker.
/// Drag it (it keeps spinning a little when flung), swipe on the trackpad, or turn the mouse wheel;
/// it always settles on a step. A dot marks `marker` (the default).
struct ValueWheel: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 0.5
    var majorEvery: Double = 5
    var marker: Double? = nil

    /// Where the drum is while a finger or the trackpad turns it (between steps); nil when at rest.
    @State private var live: Double?
    @State private var dragStart: Double?
    @State private var scroll = WheelScroll()
    @State private var hovering = false
    /// Where the pointer is over the wheel, and how wide the wheel is: to grow the dot when it's pointed at.
    @State private var pointer: CGPoint?
    @State private var width: CGFloat = 0
    /// Points of drum surface per step.
    static let spacing: CGFloat = 7

    var body: some View {
        WheelDrum(position: live ?? value, range: range, step: step, majorEvery: majorEvery, marker: marker,
                  grow: dotGrows ? 1.35 : 1)
            .animation(live == nil ? .spring(response: 0.4, dampingFraction: 0.86) : nil, value: value)
            .animation(.easeOut(duration: 0.12), value: dotGrows)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14),
                                         .init(color: .black, location: 0.86), .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
            .overlay(alignment: .top) {
                // Flat accent, like the bars and pills elsewhere: no gradient or glow.
                Capsule()
                    .fill(Theme.accent)
                    .frame(width: Theme.line, height: 18)
                    .padding(.top, 12)   // level with the tallest tick, so it covers it; under the default's dot, with a little gap, like the dot on an i
            }
            .frame(height: 43)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onContinuousHover { phase in
                if case .active(let p) = phase { pointer = p } else { pointer = nil }
            }
            .contentShape(Rectangle())
            .gesture(drag)
            .ownsSideSwipes()
            .onHover { inside in
                guard inside != hovering else { return }
                hovering = inside
                if inside {
                    NSCursor.resizeLeftRight.push()
                    scroll.start(precise: { turn(by: $0) }, settle: { settle() }, notch: { nudge($0) })
                } else {
                    NSCursor.pop()
                    scroll.stop()
                }
            }
            .onDisappear {
                // Leaving the page under the pointer (Save) never sends a hover-out.
                if hovering { NSCursor.pop(); hovering = false }
                scroll.stop()
            }
            .accessibilityElement()
            .accessibilityLabel("Offset")
            .accessibilityValue("\(Format.wheelValue(value)) dB")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: nudge(1)
                case .decrement: nudge(-1)
                @unknown default: break
                }
            }
    }

    /// Like the Equalizer's points: bigger with the pointer on the dot or the marker under it, and while turning.
    private var dotGrows: Bool {
        if dragStart != nil || live != nil { return true }
        guard let p = pointer else { return false }
        let mid = width / 2
        if abs(p.x - mid) <= 7 && p.y >= 10 && p.y <= 31 { return true }   // the marker line
        guard let marker, width > 0 else { return false }
        let radius = Double(width) / 2
        let theta = (marker - value) / step * Double(Self.spacing) / radius
        guard abs(theta) < .pi / 2 else { return false }
        let x = CGFloat(radius + radius * sin(theta))
        return hypot(p.x - x, p.y - WheelDrum.dotY) <= 9
    }

    // MARK: Turning

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { g in
                let start = dragStart ?? value
                dragStart = start
                // The drum moves with the finger: dragging right brings lower values to the marker.
                follow(start - Double(g.translation.width / Self.spacing) * step)
            }
            .onEnded { g in
                let start = dragStart ?? value
                dragStart = nil
                // Flung: carry on to where the gesture was heading, then settle there.
                let target = start - Double(g.predictedEndTranslation.width / Self.spacing) * step
                land(on: target)
            }
    }

    /// Trackpad: points of travel since the last event.
    private func turn(by points: CGFloat) {
        follow((live ?? value) - Double(points / Self.spacing) * step)
    }

    /// Mouse wheel notch or accessibility: one step.
    private func nudge(_ steps: Int) {
        land(on: value + Double(steps) * step)
    }

    private func settle() {
        guard let live else { return }
        land(on: live)
    }

    /// Follows the hand, with some give past the ends; the value moves in whole steps.
    private func follow(_ position: Double) {
        let lo = range.lowerBound, hi = range.upperBound
        let p = position < lo ? lo - (lo - position) * 0.3 : position > hi ? hi + (position - hi) * 0.3 : position
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            live = p
            let snapped = quantize(p)
            if snapped != value {
                if snapped.rounded() == snapped { Self.tick() }
                value = snapped
            }
        }
    }

    /// Ends on a step, springing there from wherever the drum is.
    private func land(on target: Double) {
        let snapped = quantize(target)
        withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
            if snapped != value, snapped.rounded() == snapped { Self.tick() }
            value = snapped
            live = nil
        }
    }

    private func quantize(_ v: Double) -> Double {
        let q = (v / step).rounded() * step
        return min(range.upperBound, max(range.lowerBound, q))
    }

    /// A detent on Force Touch trackpads at every whole dB, like a real notched wheel.
    private static func tick() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

/// The drum, seen from the front: ticks crowd together and fade towards the edges as they turn away.
/// Animatable, so springing to a new value turns the drum rather than jumping.
private struct WheelDrum: View, Animatable {
    var position: Double
    let range: ClosedRange<Double>
    let step: Double
    let majorEvery: Double
    let marker: Double?
    /// The default's dot: 1, or bigger when pointed at or turning.
    var grow: Double = 1

    /// The dot's centre, above the marker line.
    static let dotY: CGFloat = 5.5

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(position, grow) }
        set { position = newValue.first; grow = newValue.second }
    }

    var body: some View {
        Canvas { ctx, size in
            let radius = Double(size.width) / 2
            let centre = Double(size.width) / 2
            let baseline: CGFloat = 26   // room above the ticks for the dot, grown
            let spacing = Double(ValueWheel.spacing)
            let reach = Int((Double.pi / 2 * radius) / spacing) + 1
            let index = (position - range.lowerBound) / step
            let lastIndex = Int(((range.upperBound - range.lowerBound) / step).rounded())

            for i in max(0, Int(index) - reach)...min(lastIndex, Int(index) + reach + 1) {
                let theta = (Double(i) - index) * spacing / radius
                guard abs(theta) < .pi / 2 else { continue }
                let x = CGFloat(centre + radius * sin(theta))
                let facing = cos(theta)                 // 1 at the marker, 0 at the edge
                let v = range.lowerBound + Double(i) * step
                let major = abs(v / majorEvery - (v / majorEvery).rounded()) < 1e-6
                let whole = abs(v - v.rounded()) < 1e-6
                let height: CGFloat = major ? 14 : whole ? 9 : 5
                let width = (major ? Theme.mainLine : Theme.subLine) * CGFloat(0.5 + 0.5 * facing)   // thinner only as it turns away
                let tick = Path(roundedRect: CGRect(x: x - width / 2, y: baseline - height, width: width, height: height),
                                cornerRadius: width / 2)
                ctx.fill(tick, with: .color(.primary.opacity((major ? 0.85 : 0.45) * pow(facing, 1.5))))
                if major {
                    var label = ctx.resolve(Text(Format.wheelValue(v))
                        .font(.system(size: 9, weight: .medium)))   // like the Equalizer's frequencies
                    // The chart's and Equalizer's label colour; only the last stretch towards the edge fades.
                    label.shading = .color(Color(nsColor: .secondaryLabelColor).opacity(min(1, max(0, (facing - 0.5) / 0.25))))
                    ctx.draw(label, at: CGPoint(x: x, y: baseline + 4), anchor: .top)
                }
                if let marker, abs(v - marker) < 1e-6 {
                    // Always at the top, so it sits above the marker line too rather than under it.
                    // White, 8 pt and lightly shadowed, like the Equalizer's points.
                    let d = 8 * grow
                    let dot = Path(ellipseIn: CGRect(x: x - d / 2, y: Self.dotY - d / 2, width: d, height: d))
                    ctx.drawLayer { layer in
                        layer.opacity = facing
                        layer.addFilter(.shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5))
                        layer.fill(dot, with: .color(.white))
                    }
                }
            }
        }
    }
}

/// Scroll events while the pointer is over the wheel.
@MainActor
private final class WheelScroll {
    private var monitor: Any?
    private var settleWork: DispatchWorkItem?

    func start(precise: @escaping (CGFloat) -> Void, settle: @escaping () -> Void, notch: @escaping (Int) -> Void) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
            // Either direction turns it: sideways follows the fingers, up (or the mouse wheel up) turns it up.
            let d = abs(dx) >= abs(dy) ? dx : dy
            guard d != 0 else { return event }
            if event.hasPreciseScrollingDeltas {
                // Trackpad, momentum included, so a flick spins it on; it settles once the scrolling stops.
                precise(d)
                self.settleWork?.cancel()
                let work = DispatchWorkItem { settle() }
                self.settleWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
            } else {
                notch(d > 0 ? -1 : 1)
            }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        settleWork?.cancel()
    }
}

extension Format {
    /// "100", "98.5" (in the user's locale).
    static func wheelValue(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...1)))
    }
}
