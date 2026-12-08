import SwiftUI

/// Loudness over the whole measurement: green near the target, yellow a little over, orange well over.
/// The loudest moment has a dot; under the pointer, a line shows the time and loudness there.
struct LoudnessTimeline: View {
    let curve: LoudnessCurve
    let target: Double
    var height: CGFloat = 44
    /// Time labels under it (start, end), for the larger one on a measurement's page.
    var showsTimes = false
    /// With a fullscreen button at the left of the zoom buttons: whether it's the full one now, and what
    /// the button does.
    var expanded: Bool? = nil
    var onExpand: (() -> Void)? = nil

    @State private var hoverX: CGFloat?
    /// Zoomed in this many times (both ways), looking at the part starting at `x0`/`y0` (fractions of the
    /// whole). Drag, or two fingers, to move about in it; double-click to see all of it again.
    @State private var zoom: CGFloat = Self.snapshotZoomed ? 4 : 1
    @State private var x0: CGFloat = Self.snapshotZoomed ? 0.3 : 0
    @State private var y0: CGFloat = Self.snapshotZoomed ? 0.1 : 0
    private static let snapshotZoomed = CommandLine.arguments.contains("--snapshot") && CommandLine.arguments.contains("zoomed")
    @State private var dragStart: CGPoint?
    @State private var pinchStart: CGFloat?
    @State private var scroll = EventWatcher()
    private static let maxZoom: CGFloat = 16

    var body: some View {
        // Drawn through an animatable stand-in, so a zoom glides there instead of jumping.
        AnimatedViewport(view: Viewport(zoom: zoom, x0: x0, y0: y0)) { content($0) }
    }

    private func content(_ view: Viewport) -> some View {
        let scale = Scale(curve: curve, target: target)
        return VStack(spacing: 4) {
            HStack(spacing: 2) {
                if let expanded, let onExpand {
                    zoomButton(expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                               label: expanded ? "Exit Full Screen" : "Full Screen", enabled: true, action: onExpand)
                }
                Spacer()
                zoomButton("minus.magnifyingglass", label: "Zoom Out", enabled: zoom > 1) { zoom(by: 0.5) }
                zoomButton("plus.magnifyingglass", label: "Zoom In", enabled: zoom < Self.maxZoom) { zoom(by: 2) }
            }
            GeometryReader { geo in
                let size = geo.size
                ZStack(alignment: .topLeading) {
                    // The target, faint and dashed.
                    Path { p in
                        let y = view.y(scale.fraction(target), size)
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    .stroke(Color.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                    if curve.values.count >= 2 {
                        CurveShape(values: curve.values, scale: scale, view: view, closed: true)
                            .fill(gradient(scale, view))
                            .mask(LinearGradient(colors: [.black.opacity(0.35), .black.opacity(0.02)],
                                                 startPoint: .top, endPoint: .bottom))
                        CurveShape(values: curve.values, scale: scale, view: view, closed: false)
                            .stroke(gradient(scale, view), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                    }

                    if let hoverX, dragStart == nil, let i = index(at: hoverX, width: size.width, view: view) {
                        hoverMarks(i, size: size, scale: scale, view: view)
                    } else if let loudest = curve.loudest, curve.values.count >= 2 {
                        let i = Int(loudest.time / curve.interval)
                        let p = point(i, size: size, scale: scale, view: view)
                        if p.x >= 0, p.x <= size.width, p.y >= 0, p.y <= size.height {
                            Circle().fill(LoudnessTab.color(loudest.lufs - target))
                                .overlay(Circle().stroke(Theme.card, lineWidth: 1.5))
                                .frame(width: 7, height: 7)
                                .position(p)
                        }
                    }
                }
                .clipped()
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let at): hoverX = at.x
                    case .ended: hoverX = nil
                    }
                }
                .onHover { inside in if inside { watchScroll(size) } else { scroll.stop() } }
                .onDisappear { scroll.stop() }
                .gesture(pan(size))
                .simultaneousGesture(MagnifyGesture().onChanged { g in
                    let start = pinchStart ?? zoom
                    pinchStart = start
                    setZoom(start * g.magnification)
                }.onEnded { _ in pinchStart = nil })
                .onTapGesture(count: 2) { withAnimation(.smooth(duration: 0.3)) { setZoom(1) } }
                .ownsSideSwipes()   // a swipe over the graph never changes tab, zoomed or not
            }
            .frame(height: height)
            // On the big one, a few LUFS values up the left side, for scale (three or four, no more).
            .padding(.leading, gutter)
            .overlay(alignment: .topLeading) {
                if gutter > 0 {
                    ForEach(ticks(scale, view), id: \.self) { v in
                        Text(LoudnessTarget.format(v))
                            .font(.system(size: 9, weight: .medium)).monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: gutter - 4, alignment: .leading)
                            .position(x: (gutter - 4) / 2, y: view.y(scale.fraction(v), CGSize(width: 1, height: height)))
                    }
                }
            }

            if showsTimes {
                HStack {
                    Text(LoudnessTab.duration(Double(view.x0) * curve.duration))
                    Spacer()
                    Text(LoudnessTab.duration(Double(min(view.x0 + 1 / view.zoom, 1)) * curve.duration))
                }
                .font(.system(size: 10)).monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.leading, gutter)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Loudness over time")
        .accessibilityValue(curve.loudest.map {
            L("Loudest at %@, %@ LUFS", LoudnessTab.duration($0.time), LoudnessTab.number($0.lufs))
        } ?? "")
    }

    /// Room at the left for the LUFS values, on the big one.
    private var gutter: CGFloat { expanded == true ? 24 : 0 }

    /// LUFS values counted from the target (−14, then −19, −24… and −9 above), spaced so there are three or
    /// four in what's on show.
    private func ticks(_ scale: Scale, _ view: Viewport) -> [Double] {
        let span = (scale.top - scale.bottom) / Double(view.zoom)
        let hi = scale.top - Double(view.y0) * (scale.top - scale.bottom)
        let lo = hi - span
        let step = [1.0, 2, 5, 10, 20].first { span / $0 <= 4 } ?? 20
        let first = ((hi - target) / step).rounded(.down)
        let last = ((lo - target) / step).rounded(.up)
        guard first >= last else { return [] }
        // Not squeezed against the top or bottom edge.
        return stride(from: first, through: last, by: -1).map { target + $0 * step }
            .filter { $0 < hi - step * 0.15 && $0 > lo + step * 0.15 }
    }

    // MARK: Zooming and moving about

    /// The part of the whole graph on show.
    struct Viewport {
        var zoom: CGFloat
        var x0: CGFloat
        var y0: CGFloat

        func x(_ fraction: CGFloat, _ size: CGSize) -> CGFloat { (fraction - x0) * zoom * size.width }
        func y(_ fraction: Double, _ size: CGSize) -> CGFloat { (CGFloat(fraction) - y0) * zoom * size.height }
    }

    /// Hands its content the viewport part of the way through an animation. It moves in log zoom and about
    /// the centre, so zooming in or out glides evenly and stays centred where it was.
    private struct AnimatedViewport<Content: View>: View, Animatable {
        var view: Viewport
        let content: (Viewport) -> Content

        var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
            get {
                AnimatablePair(Foundation.log(view.zoom), AnimatablePair(view.x0 + 0.5 / view.zoom, view.y0 + 0.5 / view.zoom))
            }
            set {
                let z = exp(newValue.first)
                view = Viewport(zoom: z, x0: newValue.second.first - 0.5 / z, y0: newValue.second.second - 0.5 / z)
            }
        }

        var body: some View { content(view) }
    }

    private func zoomButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        ZoomButton(symbol: symbol, enabled: enabled, action: action).accessibilityLabel(L(label))
    }

    /// About the middle of what's on show.
    private func zoom(by factor: CGFloat) {
        withAnimation(.smooth(duration: 0.3)) { setZoom(zoom * factor) }
    }

    private func setZoom(_ z: CGFloat) {
        let new = min(max(z, 1), Self.maxZoom)
        let cx = x0 + 0.5 / zoom, cy = y0 + 0.5 / zoom
        zoom = new
        moveTo(x: cx - 0.5 / new, y: cy - 0.5 / new)
    }

    /// Kept inside the graph: never past its start, end, top or bottom.
    private func moveTo(x: CGFloat, y: CGFloat) {
        let room = 1 - 1 / zoom
        x0 = min(max(x, 0), room)
        y0 = min(max(y, 0), room)
    }

    /// Click and drag, the graph following the hand.
    private func pan(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { g in
                guard zoom > 1 else { return }
                let start = dragStart ?? CGPoint(x: x0, y: y0)
                dragStart = start
                moveTo(x: start.x - g.translation.width / (size.width * zoom),
                       y: start.y - g.translation.height / (size.height * zoom))
            }
            .onEnded { _ in dragStart = nil }
    }

    /// Two fingers, while zoomed in: the graph moves with them (and the tabs stay put).
    private func watchScroll(_ size: CGSize) {
        scroll.start(.scrollWheel) { event in
            guard zoom > 1, event.hasPreciseScrollingDeltas, size.width > 0 else { return event }
            moveTo(x: x0 - event.scrollingDeltaX / (size.width * zoom),
                   y: y0 - event.scrollingDeltaY / (size.height * zoom))
            return nil
        }
    }

    private func index(at x: CGFloat, width: CGFloat, view: Viewport) -> Int? {
        guard curve.values.count >= 2, width > 0 else { return nil }
        let fraction = view.x0 + x / width / view.zoom
        let i = Int((fraction * CGFloat(curve.values.count - 1)).rounded())
        return min(max(i, 0), curve.values.count - 1)
    }

    private func point(_ i: Int, size: CGSize, scale: Scale, view: Viewport) -> CGPoint {
        CGPoint(x: view.x(CGFloat(i) / CGFloat(max(curve.values.count - 1, 1)), size),
                y: view.y(scale.fraction(Double(curve.values[i])), size))
    }

    @ViewBuilder
    private func hoverMarks(_ i: Int, size: CGSize, scale: Scale, view: Viewport) -> some View {
        let p = point(i, size: size, scale: scale, view: view)
        let value = Double(curve.values[i])
        Path { path in
            path.move(to: CGPoint(x: p.x, y: 0))
            path.addLine(to: CGPoint(x: p.x, y: size.height))
        }
        .stroke(Color.primary.opacity(0.35), lineWidth: 1)
        if value.isFinite {
            Circle().fill(LoudnessTab.color(value - target))
                .overlay(Circle().stroke(Theme.card, lineWidth: 1.5))
                .frame(width: 7, height: 7)
                .position(p)
        }
        // The time quiet and grey, then the loudness in its colour: two things, not a sentence.
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(LoudnessTab.duration(Double(i) * curve.interval))
                .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            if value.isFinite {
                Text(LoudnessTab.number(value)).font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(LoudnessTab.color(value - target))
            } else {
                Text("Silence").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            }
        }
            .monospacedDigit()
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(.regularMaterial, in: Capsule())
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidth = $0 }
            .position(x: min(max(p.x, labelWidth / 2), size.width - labelWidth / 2), y: 8)
    }

    @State private var labelWidth: CGFloat = 90

    /// Top to bottom: orange more than 2 LU over the target, yellow 1–2 over, green below that. Laid over the
    /// whole graph, so zoomed in it shows the bands of the part on show.
    private func gradient(_ scale: Scale, _ view: Viewport) -> LinearGradient {
        let orange = scale.fraction(target + 2), yellow = scale.fraction(target + 1)
        return LinearGradient(stops: [
            .init(color: Theme.loud, location: 0),
            .init(color: Theme.loud, location: orange),
            .init(color: .yellow, location: orange),
            .init(color: .yellow, location: yellow),
            .init(color: Theme.safe, location: yellow),
            .init(color: Theme.safe, location: 1),
        ], startPoint: UnitPoint(x: 0, y: -view.y0 * view.zoom),
           endPoint: UnitPoint(x: 0, y: (1 - view.y0) * view.zoom))
    }

    /// Maps loudness to height: the top a little above the loudest moment (or the target), the bottom a little
    /// under the quieter parts (silence doesn't count), 14–30 LU in all.
    struct Scale {
        let top: Double
        let bottom: Double
        let target: Double

        init(curve: LoudnessCurve, target: Double) {
            let loudest = curve.loudest?.lufs ?? target
            top = max(target + 4, (loudest + 1.5).rounded(.up))
            let heard = curve.values.filter { $0 > -70 }.sorted()
            let quiet = heard.isEmpty ? target - 10 : Double(heard[heard.count / 10]) - 3
            bottom = min(max(quiet, top - 30), top - 14)
            self.target = target
        }

        func fraction(_ v: Double) -> Double {
            guard v.isFinite else { return 1 }
            return min(max((top - v) / (top - bottom), 0), 1)
        }

        func y(_ v: Double, height: CGFloat) -> CGFloat { CGFloat(fraction(v)) * height }
    }

    private struct CurveShape: Shape {
        let values: [Float]
        let scale: Scale
        let view: Viewport
        let closed: Bool

        func path(in rect: CGRect) -> Path {
            var p = Path()
            let last = CGFloat(max(values.count - 1, 1))
            var firstX: CGFloat = 0, lastX: CGFloat = 0
            for (i, v) in values.enumerated() {
                let pt = CGPoint(x: view.x(CGFloat(i) / last, rect.size), y: view.y(scale.fraction(Double(v)), rect.size))
                if i == 0 { p.move(to: pt); firstX = pt.x } else { p.addLine(to: pt) }
                lastX = pt.x
            }
            if closed {
                p.addLine(to: CGPoint(x: lastX, y: rect.height))
                p.addLine(to: CGPoint(x: firstX, y: rect.height))
                p.closeSubpath()
            }
            return p
        }
    }
}

/// A small magnifier over the timeline: grey, white under the pointer, faint when it can't go further.
private struct ZoomButton: View {
    let symbol: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 22, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(IconButton())
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
    }
}
