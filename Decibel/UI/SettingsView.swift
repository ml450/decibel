import SwiftUI

/// Everything that used to live in the gear menu, plus the accent colour.
struct SettingsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings")
            Divider()
            VStack(spacing: 8) {
                section("General") {
                    toggleRow("Launch at login",
                              isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    Divider()
                    toggleRow("Show level in menu bar",
                              isOn: Binding(get: { model.showLevelInMenuBar }, set: { model.showLevelInMenuBar = $0 }))
                    Divider()
                    toggleRow("Press Control ⌃ twice to open",
                              isOn: Binding(get: { model.controlTwice }, set: { model.controlTwice = $0 }))
                    if model.controlTwiceNeedsAccess {
                        row("Needs Accessibility access") {
                            Button("Allow") { VolumeKeys.openAccessibilitySettings() }.buttonStyle(.pill(.prominent))
                        }
                    }
                    Divider()
                    row("Language") { LanguagePicker() }
                }

                section("Appearance") {
                    AccentPicker()
                    Divider()
                    SafeColorRow()
                }

                // Three equal buttons. The version and what a check found sit in the footer, as on the
                // other pages. (⌘Q quits, from the app's menu.)
                Card {
                    HStack(spacing: 8) {
                        UpdateButton()
                        actionButton("Share") { ShareDecibel.showMenu(below: shareFrame) }
                            .background(GeometryReader { g in
                                Color.clear.onAppear { shareFrame = g.frame(in: .named(PanelRoot.space)) }
                                    .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in shareFrame = f }
                            })
                        actionButton("Uninstall", destructive: true) { Uninstaller.confirmAndUninstall(model: model) }
                    }
                }
            }
            .padding(12)
        }
    }


    // MARK: Building blocks

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        SectionCard(title: title) { content() }
    }

    /// Where the Share button is (window coordinates, from the top), so its menu opens under it.
    @State private var shareFrame: CGRect = .zero

    /// Every button in Settings has this width, so they line up.
    static let buttonWidth: CGFloat = 100


    private func row(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack {
            Text(L(title)).font(.system(size: 13))
            Spacer()
            trailing()
        }
        .frame(minHeight: 30)
    }

    /// Equal shares of the row.
    private func actionButton(_ title: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(L(title), role: destructive ? .destructive : nil, action: action)
            .buttonStyle(.pill(destructive ? .destructive : .normal, wide: true))
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        row(title) {
            Toggle(L(title), isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .tint(Theme.accent)   // only the switches take the accent; buttons and menus stay neutral
        }
    }
}

/// The colour of levels under 80 dB: a dot in that colour opens the colour wheel under it; reset (shown
/// once it's been changed) brings back plain green.
private struct SafeColorRow: View {
    @State private var appearance = Appearance.shared
    @State private var open = false
    @State private var hovered = false
    @State private var rowWidth: CGFloat = 0

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Color under 80 dB").font(.system(size: 13))
                Spacer()
                if appearance.safeHue != nil {
                    Button {
                        withAnimation(.smooth(duration: 0.25)) { appearance.safeHue = nil }
                    } label: {
                        Image(systemName: "arrow.counterclockwise").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset to green")
                    .transition(.opacity)
                }
                Circle().fill(appearance.safeColor)
                    .frame(width: 20, height: 20)
                    .padding(3)
                    .overlay(Circle().strokeBorder(open ? appearance.safeColor : .white.opacity(hovered ? 0.85 : 0),
                                                   lineWidth: open ? 2 : 1.5))
                    .contentShape(Circle())
                    .onHover { hovered = $0 }
                    .onTapGesture { withAnimation(.smooth(duration: 0.25)) { open.toggle() } }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Color under 80 dB")
                    // Centred under the rainbow dot above: the accent dots share the row in equal parts.
                    .padding(.trailing, max(0, rowWidth / CGFloat(AccentChoice.allCases.count) / 2 - 13))
            }
            .frame(minHeight: 26)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
            .animation(.easeOut(duration: 0.15), value: hovered)
            if open {
                ColorWheel(hue: Binding(get: { appearance.safeHue ?? Appearance.greenHue },
                                        set: { appearance.safeHue = $0 }),
                           saturation: $appearance.safeSaturation)
                    .frame(width: 132, height: 132)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            }
        }
    }
}

/// A row of colour dots, the last one a rainbow that opens a colour wheel; the panel recolours as you pick.
private struct AccentPicker: View {
    @State private var appearance = Appearance.shared
    @State private var hovered: AccentChoice?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Accent color").font(.system(size: 13))
            HStack(spacing: 0) {
                ForEach(AccentChoice.allCases) { choice in
                    let selected = appearance.accent == choice
                    swatch(choice)
                        .frame(width: 20, height: 20)
                        .overlay {
                            if selected {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                    .shadow(radius: 1)
                            }
                        }
                        .padding(3)
                        // Picked: a ring in its colour. Under the pointer: a thin white ring fades in.
                        .overlay(Circle().strokeBorder(selected ? choice.color : .white.opacity(hovered == choice ? 0.85 : 0),
                                                       lineWidth: selected ? 2 : 1.5))
                        .animation(.easeOut(duration: 0.15), value: hovered)
                        .frame(maxWidth: .infinity)
                        .contentShape(Circle())
                        .onHover { inside in
                            if inside { hovered = choice } else if hovered == choice { hovered = nil }
                        }
                        .onTapGesture { withAnimation(.smooth(duration: 0.25)) { appearance.accent = choice } }
                }
            }
            if appearance.accent == .custom {
                ColorWheel(hue: $appearance.customHue, saturation: $appearance.customSaturation)
                    .frame(width: 132, height: 132)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
            }
        }
    }

    @ViewBuilder
    private func swatch(_ choice: AccentChoice) -> some View {
        if choice == .custom {
            Circle().fill(AngularGradient(colors: ColorWheel.hues, center: .center))
        } else {
            Circle().fill(choice.color.gradient)
        }
    }
}

/// Hue around the circle, saturation from the centre (white) to the edge. Drag or click to pick.
struct ColorWheel: View {
    @Binding var hue: Double
    @Binding var saturation: Double

    static let hues: [Color] = stride(from: 0.0, through: 1.0, by: 1.0 / 12).map { Color(hue: $0, saturation: 1, brightness: 0.96) }

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let radius = size / 2
            let centre = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            // Hue 0 at the right, increasing counter-clockwise, matching AngularGradient's layout.
            let angle = hue * 2 * .pi
            let knob = CGPoint(x: centre.x + cos(angle) * radius * saturation,
                               y: centre.y + sin(angle) * radius * saturation)
            ZStack {
                Circle().fill(AngularGradient(colors: Self.hues, center: .center))
                Circle().fill(RadialGradient(colors: [.white, .white.opacity(0)], center: .center,
                                             startRadius: 0, endRadius: radius))
                Circle().strokeBorder(.white.opacity(0.15), lineWidth: 1)
                Circle()
                    .fill(Color(hue: hue, saturation: saturation, brightness: 0.96))
                    .frame(width: 16, height: 16)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                    .position(knob)
            }
            .frame(width: size, height: size)
            .position(centre)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let dx = g.location.x - centre.x, dy = g.location.y - centre.y
                var a = atan2(dy, dx) / (2 * .pi)
                if a < 0 { a += 1 }
                hue = a
                saturation = min(1, max(0.15, sqrt(dx * dx + dy * dy) / radius))
            })
        }
    }
}

/// "Update" checks (the footer says what it found); with a newer version there, it turns blue and installs.
private struct UpdateButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let updater = model.updater
        switch updater.state {
        case .available:
            // Found one: the same button turns blue and installs it.
            Button("Install") { Task { await updater.install(beforeQuit: { model.flush() }) } }
                .buttonStyle(.pill(.prominent, wide: true))
        case .checking, .installing:
            Button {} label: { ProgressView().controlSize(.small) }
                .buttonStyle(.pill(.normal, wide: true))
                .disabled(true)
        case .idle, .upToDate, .failed:
            Button("Update") { Task { await updater.check() } }
                .buttonStyle(.pill(.normal, wide: true))
        }
    }
}

/// EN | NO. Picking the other one restarts Decibel in it.
private struct LanguagePicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: String?

    private static let choices = [("en", "EN"), ("nb", "NO")]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.choices, id: \.0) { code, label in
                let on = model.language == code
                Button { model.setLanguage(code) } label: {
                    Text(label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(on ? Color.white : hovered == code ? Color.primary : Color.secondary)
                        .frame(width: 34, height: 22)
                        .background(Capsule().fill(on ? AnyShapeStyle(Theme.accent)
                                                      : AnyShapeStyle(Color.primary.opacity(hovered == code ? (scheme == .dark ? 0.14 : 0.09) : 0))))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? code : (hovered == code ? nil : hovered) }
                .accessibilityLabel(code == "en" ? "English" : "Norsk")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05)))
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}
