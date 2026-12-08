import AppKit
import SwiftUI

/// The text in the app's language (Settings › Language), for words built in code or passed around as a
/// String. Unknown keys come back as they are, so a device or app name passes through untouched.
func L(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: nil, table: nil)
}

/// `L` with values filled in: L("%@ LU louder", "1.2").
func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), locale: Locale.current, arguments: args)
}

/// The accent colour the user picked in Settings.
enum AccentChoice: String, CaseIterable, Identifiable {
    case blue, pink, magenta, orange, red, green, teal, custom

    var id: String { rawValue }

    var name: String {
        switch self {
        case .blue: L("Decibel blue")
        case .pink: L("Pink")
        case .magenta: L("Magenta")
        case .orange: L("Orange")
        case .red: L("Red")
        case .green: L("Green")
        case .teal: L("Teal")
        case .custom: L("Custom")
        }
    }

    @MainActor var color: Color {
        switch self {
        case .blue: Color(red: 0.30, green: 0.45, blue: 0.97)
        case .pink: Color(red: 1.00, green: 0.42, blue: 0.68)
        case .magenta: Color(red: 0.84, green: 0.28, blue: 0.86)
        case .orange: Color(red: 1.00, green: 0.58, blue: 0.10)
        case .red: Color(red: 0.96, green: 0.30, blue: 0.27)
        case .green: Color(red: 0.22, green: 0.76, blue: 0.40)
        case .teal: Color(red: 0.18, green: 0.68, blue: 0.80)
        case .custom: Appearance.shared.customColor
        }
    }
}

/// Holds the accent so every view that reads `Theme.accent` redraws when it changes (Observation tracks
/// the read, even through the static property).
@MainActor @Observable
final class Appearance {
    static let shared = Appearance()
    /// Off for `--snapshot`, which shares the installed app's settings.
    @ObservationIgnored var persists = true
    /// The menu bar item isn't SwiftUI; it redraws through this.
    @ObservationIgnored var onChange: (() -> Void)?

    var accent: AccentChoice = AccentChoice(rawValue: UserDefaults.standard.string(forKey: "accent") ?? "") ?? .blue {
        didSet { if persists { UserDefaults.standard.set(accent.rawValue, forKey: "accent") }; onChange?() }
    }

    /// The colour-wheel pick for `.custom`: hue around the wheel, saturation outwards; brightness stays high
    /// so the accent always reads well on the dark glass.
    var customHue: Double = UserDefaults.standard.object(forKey: "customHue") as? Double ?? Appearance.defaultCustomHue {
        didSet { if persists { UserDefaults.standard.set(customHue, forKey: "customHue") }; onChange?() }
    }
    var customSaturation: Double = UserDefaults.standard.object(forKey: "customSaturation") as? Double ?? Appearance.defaultCustomSaturation {
        didSet { if persists { UserDefaults.standard.set(customSaturation, forKey: "customSaturation") }; onChange?() }
    }

    /// A wheel pick's brightness: pure white (#FFFFFF) in the middle, easing to `full` at the rim, where a
    /// slightly dimmer colour reads better on the dark glass.
    static func wheelBrightness(_ saturation: Double, full: Double) -> Double { 1 - (1 - full) * saturation }

    /// Changed on another Mac (synced): read the colours again, without writing them back.
    func reload() {
        let d = UserDefaults.standard
        let keep = persists
        persists = false
        defer { persists = keep }
        let a = AccentChoice(rawValue: d.string(forKey: "accent") ?? "") ?? .blue
        if a != accent { accent = a }
        let h = d.object(forKey: "customHue") as? Double ?? Self.defaultCustomHue
        if h != customHue { customHue = h }
        let s = d.object(forKey: "customSaturation") as? Double ?? Self.defaultCustomSaturation
        if s != customSaturation { customSaturation = s }
        let sh = d.object(forKey: "safeHue") as? Double
        if sh != safeHue { safeHue = sh }
        let ss = d.object(forKey: "safeSaturation") as? Double ?? 0.75
        if ss != safeSaturation { safeSaturation = ss }
        let sp = d.object(forKey: "safePickHue") as? Double ?? Self.greenHue
        if sp != safePickHue { safePickHue = sp }
    }

    static let defaultCustomHue = 0.92
    static let defaultCustomSaturation = 0.65

    var customColor: Color { Color(hue: customHue, saturation: customSaturation, brightness: Self.wheelBrightness(customSaturation, full: 0.96)) }

    /// The colour of a level under 80 dB (the menu bar number, the big level, "OK"): green unless picked
    /// on the colour wheel, whatever the accent.
    var safeHue: Double? = UserDefaults.standard.object(forKey: "safeHue") as? Double {
        didSet {
            if persists {
                if let safeHue { UserDefaults.standard.set(safeHue, forKey: "safeHue") }
                else { UserDefaults.standard.removeObject(forKey: "safeHue") }
            }
            onChange?()
        }
    }
    var safeSaturation: Double = UserDefaults.standard.object(forKey: "safeSaturation") as? Double ?? 0.75 {
        didSet { if persists { UserDefaults.standard.set(safeSaturation, forKey: "safeSaturation") }; onChange?() }
    }
    /// The wheel's pick for levels under 80 dB, kept while plain green is chosen so the rainbow dot
    /// brings it back.
    var safePickHue: Double = UserDefaults.standard.object(forKey: "safePickHue") as? Double ?? Appearance.greenHue {
        didSet { if persists { UserDefaults.standard.set(safePickHue, forKey: "safePickHue") } }
    }
    /// Where the wheel's knob sits for plain green.
    static let greenHue = 0.37
    var safeColor: Color { safeHue.map { Color(hue: $0, saturation: safeSaturation, brightness: Self.wheelBrightness(safeSaturation, full: 0.88)) } ?? .green }
    var safeNSColor: NSColor {
        safeHue.map { NSColor(hue: $0, saturation: safeSaturation, brightness: Self.wheelBrightness(safeSaturation, full: 0.88), alpha: 1) } ?? .systemGreen
    }
}

@MainActor
enum Theme {
    /// Three line weights, all with round ends, the same wherever they appear: the coloured lines (slider
    /// bars, the EQ curve, the wheel's marker); the main grey ones, at a labelled value (the EQ's grid
    /// lines, the wheel's numbered ticks); and the ones between those (the wheel's other ticks).
    static let line: CGFloat = 5
    static let mainLine: CGFloat = 2.5
    static let subLine: CGFloat = 1.5

    /// Card headings ("Average", "Devices", Settings sections), the same size as the footer.
    static let cardHeading = Font.system(size: 12, weight: .semibold)


    /// Accent colour, chosen in Settings (default: Health app "Hearing" blue).
    static var accent: Color { Appearance.shared.accent.color }
    /// Text and icons on the accent: white, or near-black once the accent is so light (a custom pick near
    /// the wheel's white middle) that white would vanish on it.
    static var onAccent: Color { on(accent) }

    /// White on `color`, or near-black if it's too light for white.
    static func on(_ color: Color) -> Color {
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return .white }
        let luminance = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        return luminance > 0.72 ? Color(white: 0.12) : .white
    }
    /// "Too loud" stays distinguishable from the accent, even when the accent is orange.
    static var loud: Color { Appearance.shared.accent == .orange ? .red : .orange }

    /// Cards sit on the popover's material, so they are a translucent lift rather than an opaque fill.
    static let card = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.07) : NSColor(white: 1, alpha: 0.75)
    })

    /// "Fine" levels: classic green with the default Decibel blue, otherwise the chosen accent.
    static var safe: Color { Appearance.shared.safeColor }

    /// Under 80 dB the level is `safe`; 80–90 is a yellow warning; over 90 red
    /// (purple when the accent itself is red, so the two never blur).
    static func levelColor(_ db: Double) -> Color {
        db < 80 ? safe : db <= 90 ? .yellow : (Appearance.shared.accent == .red ? .purple : .red)
    }

    static func levelNSColor(_ db: Double) -> NSColor {
        db < 80 ? Appearance.shared.safeNSColor
            : db <= 90 ? .systemYellow : (Appearance.shared.accent == .red ? .systemPurple : .systemRed)
    }
}

enum Format {
    static func duration(_ seconds: Double) -> String {
        if seconds <= 0 { return L("0 min") }
        if seconds < 60 { return "\(Int(seconds)) s" }
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
        f.unitsStyle = .abbreviated
        return f.string(from: seconds) ?? "–"
    }

    static func db(_ value: Double?) -> String {
        value.map { String(format: "%.0f", $0) } ?? "–"
    }

    static func rangeLabel(_ range: TimeRange, _ interval: DateInterval) -> String {
        if range == .day {
            let cal = Calendar.current
            if cal.isDateInToday(interval.start) { return L("Today") }
            if cal.isDateInYesterday(interval.start) { return L("Yesterday") }
            return interval.start.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        }
        let f = DateIntervalFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: interval.start, to: interval.end.addingTimeInterval(-1))
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A card with a small grey heading, as used by Settings.
struct SectionCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        Card {
            Text(L(title)).font(Theme.cardHeading).foregroundStyle(.secondary)
            content
        }
    }
}

struct CardTitle: View {
    let title: String
    let symbol: String
    var trailing: String? = nil

    var body: some View {
        HStack {
            Label(L(title), systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.accent)
            Spacer()
            if let trailing {
                Text(trailing).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

struct BigValue: View {
    let value: String
    let unit: String
    var color: Color = .primary
    var size: CGFloat = 34

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(value)
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
                .monospacedDigit()
            Text(unit)
                .font(.system(size: size * 0.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }
}

struct DeviceIcon: View {
    let symbol: String
    var size: CGFloat = 32
    /// Grey instead of blue: an output that isn't the one playing (like the Sound menu's icons).
    var muted = false
    var highlighted = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = Circle()   // flat, like the device list's icons: no gradient, no shine
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .medium))
            .foregroundStyle(muted ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.onAccent))
            .contentTransition(.symbolEffect(.replace))
            .frame(width: size, height: size)
            .background {
                ZStack {
                    shape.fill(Color.primary.opacity(scheme == .dark ? (highlighted ? 0.24 : 0.14)
                                                                     : (highlighted ? 0.16 : 0.08)))
                    shape.fill(Theme.accent).opacity(muted ? 0 : 1)
                }
            }
    }
}

/// Thin 5 pt slider used for volume and track progress. A small glossy knob appears on hover and while
/// dragging (as in Spotify and macOS); it grows in place, and only its appearance is animated.
struct ThinSlider: View {
    let value: Double                         // 0…1
    var onChange: ((Double) -> Void)? = nil   // live, while dragging
    var onEnd: ((Double) -> Void)? = nil      // when released

    @State private var drag: Double?
    @State private var hovering = false

    var body: some View {
        let fraction = min(1, max(0, drag ?? value))
        let pressed = drag != nil || hovering
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25))
                Capsule().fill(Theme.accent).frame(width: fraction > 0 ? max(Theme.line, geo.size.width * fraction) : 0)
            }
            .frame(height: Theme.line)
            .overlay(alignment: .leading) {
                Circle()
                    .fill(LinearGradient(colors: [.white, Color(white: 0.86)], startPoint: .top, endPoint: .bottom))
                    .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                    .frame(width: 11, height: 11)
                    .scaleEffect(pressed ? 1 : 0.4)
                    .opacity(pressed ? 1 : 0)
                    .animation(.smooth(duration: 0.15), value: pressed)
                    .offset(x: geo.size.width * fraction - 5.5)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let x = min(1, max(0, Double(g.location.x / geo.size.width)))
                        drag = x
                        onChange?(x)
                    }
                    .onEnded { g in
                        onEnd?(min(1, max(0, Double(g.location.x / geo.size.width))))
                        drag = nil
                    }
            )
        }
        .frame(height: 12)
    }
}

// MARK: Pills

/// The app's one button look, after macOS's own alert buttons: a soft capsule with regular text;
/// prominent ones take the accent. `wide` buttons fill the row, for the actions that end a card.
struct PillButtonStyle: ButtonStyle {
    enum Kind { case normal, prominent, destructive }
    var kind: Kind = .normal
    var minWidth: CGFloat? = nil
    var wide = false
    /// A circle, for a lone symbol (Back, Reset).
    var round = false
    var diameter: CGFloat = 30

    func makeBody(configuration: Configuration) -> some View {
        Pill(kind: kind, pressed: configuration.isPressed, minWidth: minWidth, wide: wide, round: round,
             diameter: diameter) { configuration.label }
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
    static func pill(_ kind: PillButtonStyle.Kind = .normal, minWidth: CGFloat? = nil, wide: Bool = false,
                     round: Bool = false, diameter: CGFloat = 30) -> PillButtonStyle {
        PillButtonStyle(kind: kind, minWidth: minWidth, wide: wide, round: round, diameter: diameter)
    }
}

extension EnvironmentValues {
    /// Pills drawn as an outline, like the −14 LUFS button: a light grey edge, no fill (Settings).
    @Entry var outlinedPills = false
}

/// The capsule itself, with a lift on hover; shared by pill buttons and pill menus.
struct Pill<Content: View>: View {
    var kind: PillButtonStyle.Kind = .normal
    var pressed = false
    var minWidth: CGFloat? = nil
    var wide = false
    var round = false
    var diameter: CGFloat = 30
    @ViewBuilder var content: Content
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.outlinedPills) private var outlined

    var body: some View {
        if outlined && !round { outline } else { capsule }
    }

    /// A light grey edge, brighter on hover; prominent ones take the accent for edge and text.
    private var outline: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return content
            .font(.system(size: 13))
            .lineLimit(1)
            .foregroundStyle(kind == .prominent ? AnyShapeStyle(Theme.accent)
                             : kind == .destructive ? AnyShapeStyle(Color.red) : AnyShapeStyle(Color.primary))
            .padding(.horizontal, 14)
            .padding(.vertical, wide ? 9 : 7)
            .frame(minWidth: minWidth, maxWidth: wide ? .infinity : nil)
            .background {
                shape.strokeBorder(kind == .prominent ? AnyShapeStyle(Theme.accent)
                                   : AnyShapeStyle(Color.primary.opacity(hovering ? 0.4 : 0.25)), lineWidth: 1.5)
            }
            .opacity(!enabled ? 0.45 : pressed ? 0.7 : 1)
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(.smooth(duration: 0.3), value: hovering)
    }

    private var capsule: some View {
        content
            .font(.system(size: 13))
            .lineLimit(1)
            .foregroundStyle(kind == .prominent ? AnyShapeStyle(Theme.onAccent)
                             : kind == .destructive ? AnyShapeStyle(Color.red) : AnyShapeStyle(Color.primary))
            .padding(.horizontal, round ? 0 : 14)
            .padding(.vertical, round ? 0 : wide ? 9 : 7)
            .frame(width: round ? diameter : nil, height: round ? diameter : nil)
            .frame(minWidth: minWidth, maxWidth: wide ? .infinity : nil)
            .background {
                if kind == .prominent {
                    Capsule().fill(Theme.accent).brightness(hovering ? 0.06 : 0)
                } else {
                    // A clear grey, like macOS's secondary buttons, a touch lighter on hover.
                    Capsule().fill(Color.primary.opacity(scheme == .dark ? (hovering ? 0.17 : 0.12) : (hovering ? 0.1 : 0.065)))
                }
            }
            .opacity(!enabled ? 0.45 : pressed ? 0.7 : 1)
            .contentShape(Capsule())
            .onHover { hovering = $0 }
            .animation(.smooth(duration: 0.3), value: hovering)
    }
}

/// A pill for menus: a title, an optional grey detail, and macOS's pop-up arrows so it reads as a menu.
struct PillLabel: View {
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    var weight: Font.Weight? = nil

    var body: some View {
        Pill {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .semibold)) }
                Text(title).fontWeight(weight)
                if let detail { Text(detail).foregroundStyle(.secondary) }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 1)
            }
        }
    }
}

extension View {
    /// Turns a `Menu` with a `PillLabel` into a plain pill.
    func pillMenu() -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}

extension Format {
    /// "14" for an hour, "Fri 4 Dec" for a day or longer.
    static func bucketLabel(_ date: Date, range: TimeRange) -> String {
        range == .day
            ? date.formatted(.dateTime.hour())
            : date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}

/// The switch, drawn in SwiftUI at the size of macOS's small one (44 × 20): AppKit's lost its glass while a
/// page slid in and showed black until it settled. Accent when on, soft grey when off, a white pill knob.
struct PanelSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        PanelSwitch(isOn: configuration.$isOn)
            .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

private struct PanelSwitch: View {
    @Binding var isOn: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule()
                .fill(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(scheme == .dark ? 0.18 : 0.12)))
            Capsule()
                .fill(.white)
                .frame(width: 26, height: 16)
                .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                .padding(2)
        }
        .frame(width: 44, height: 20)
        .opacity(enabled ? 1 : 0.5)
        .contentShape(Capsule())
        .onTapGesture { isOn.toggle() }
        .animation(.snappy(duration: 0.2), value: isOn)
    }
}
