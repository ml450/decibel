import SwiftUI

/// Loudness over the whole measurement: green near the target, yellow a little over, orange well over.
/// The loudest moment has a dot; under the pointer, a line shows the time and loudness there.
struct LoudnessTimeline: View {
    let curve: LoudnessCurve
    let target: Double
    var height: CGFloat = 44
    /// Time labels under it (start, end), for the larger one on a measurement's page.
    var showsTimes = false

    @State private var hoverX: CGFloat?

    var body: some View {
        let scale = Scale(curve: curve, target: target)
        VStack(spacing: 3) {
            GeometryReader { geo in
                let size = geo.size
                ZStack(alignment: .topLeading) {
                    // The target, faint and dashed.
                    Path { p in
                        let y = scale.y(target, height: size.height)
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    .stroke(Color.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                    if curve.values.count >= 2 {
                        CurveShape(values: curve.values, scale: scale, closed: true)
                            .fill(gradient(scale))
                            .mask(LinearGradient(colors: [.black.opacity(0.35), .black.opacity(0.02)],
                                                 startPoint: .top, endPoint: .bottom))
                        CurveShape(values: curve.values, scale: scale, closed: false)
                            .stroke(gradient(scale), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                    }

                    if let hoverX, let i = index(at: hoverX, width: size.width) {
                        hoverMarks(i, size: size, scale: scale)
                    } else if let loudest = curve.loudest, curve.values.count >= 2 {
                        let i = Int(loudest.time / curve.interval)
                        Circle().fill(LoudnessTab.color(loudest.lufs - target))
                            .overlay(Circle().stroke(Theme.card, lineWidth: 1.5))
                            .frame(width: 7, height: 7)
                            .position(point(i, size: size, scale: scale))
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let at): hoverX = at.x
                    case .ended: hoverX = nil
                    }
                }
            }
            .frame(height: height)

            if showsTimes {
                HStack {
                    Text("0:00")
                    Spacer()
                    Text(LoudnessTab.duration(curve.duration))
                }
                .font(.system(size: 10)).monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Loudness over time")
        .accessibilityValue(curve.loudest.map {
            L("Loudest at %@, %@ LUFS", LoudnessTab.duration($0.time), LoudnessTab.number($0.lufs))
        } ?? "")
    }

    private func index(at x: CGFloat, width: CGFloat) -> Int? {
        guard curve.values.count >= 2, width > 0 else { return nil }
        let i = Int((x / width * CGFloat(curve.values.count - 1)).rounded())
        return min(max(i, 0), curve.values.count - 1)
    }

    private func point(_ i: Int, size: CGSize, scale: Scale) -> CGPoint {
        CGPoint(x: size.width * CGFloat(i) / CGFloat(max(curve.values.count - 1, 1)),
                y: scale.y(Double(curve.values[i]), height: size.height))
    }

    @ViewBuilder
    private func hoverMarks(_ i: Int, size: CGSize, scale: Scale) -> some View {
        let p = point(i, size: size, scale: scale)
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
        let label = "\(LoudnessTab.duration(Double(i) * curve.interval)) · "
            + (value.isFinite ? "\(LoudnessTab.number(value)) LUFS" : L("Silence"))
        Text(label)
            .font(.system(size: 10, weight: .semibold)).monospacedDigit()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.regularMaterial, in: Capsule())
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidth = $0 }
            .position(x: min(max(p.x, labelWidth / 2), size.width - labelWidth / 2), y: -9)
    }

    @State private var labelWidth: CGFloat = 90

    /// Top to bottom: orange more than 2 LU over the target, yellow 1–2 over, green below that.
    private func gradient(_ scale: Scale) -> LinearGradient {
        let orange = scale.fraction(target + 2), yellow = scale.fraction(target + 1)
        return LinearGradient(stops: [
            .init(color: Theme.loud, location: 0),
            .init(color: Theme.loud, location: orange),
            .init(color: .yellow, location: orange),
            .init(color: .yellow, location: yellow),
            .init(color: Theme.safe, location: yellow),
            .init(color: Theme.safe, location: 1),
        ], startPoint: .top, endPoint: .bottom)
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
        let closed: Bool

        func path(in rect: CGRect) -> Path {
            var p = Path()
            let step = rect.width / CGFloat(max(values.count - 1, 1))
            for (i, v) in values.enumerated() {
                let pt = CGPoint(x: CGFloat(i) * step, y: scale.y(Double(v), height: rect.height))
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            if closed {
                p.addLine(to: CGPoint(x: rect.width, y: rect.height))
                p.addLine(to: CGPoint(x: 0, y: rect.height))
                p.closeSubpath()
            }
            return p
        }
    }
}
