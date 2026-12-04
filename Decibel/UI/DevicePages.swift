import SwiftUI

/// Back-button header used by the panel's sub-pages.
struct PageHeader: View {
    @Environment(AppModel.self) private var model
    let title: String

    var body: some View {
        ZStack {
            Text(title).font(.headline)
            HStack {
                // A round button with just the arrow, like macOS's own.
                Button { model.goBack() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(.pill(round: true))
                .keyboardShortcut(.cancelAction)
                .help("Back")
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

    init(profile: DeviceProfile) {
        _profile = State(initialValue: profile)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Device")
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    DeviceIcon(symbol: profile.symbol, size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(profile.displayName).font(.headline).lineLimit(1)
                        Text(profile.transport.label).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    // The Mac's own speakers are what they are; everything else is speakers or headphones.
                    if !(builtInSpeakers && profile.kind == .macSpeakers) {
                        KindSwitch(kind: $profile.kind, speakers: builtInSpeakers ? .macSpeakers : .externalSpeakers)
                    }
                }
                .padding(.bottom, 2)
                // How loud it's been first; the setting behind the numbers below it.
                if model.devicesEverUsed.contains(profile.uid) || model.device?.uid == profile.uid {
                    LevelsCard(summary: model.deviceSummary)
                }
                Card {
                    HStack(alignment: .firstTextBaseline) {
                        // Reset sits by the label, where it stays put whatever the value's width.
                        HStack(spacing: 8) {
                            Text("Offset")
                            if !atDefault {
                                Button {
                                    profile.offset = profile.kind.defaultOffset
                                    profile.calibrated = false
                                } label: {
                                    Image(systemName: "arrow.counterclockwise").font(.system(size: 11, weight: .bold))
                                }
                                .buttonStyle(.pill(round: true, diameter: 24))
                                .help("Reset to \(Format.wheelValue(profile.kind.defaultOffset)) dB, the default for \(profile.kind.label.lowercased())")
                                .accessibilityLabel("Reset offset")
                                .transition(.opacity.combined(with: .scale(scale: 0.6)))
                            }
                        }
                        Spacer()
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(Format.wheelValue(profile.offset))
                                .font(.system(size: 17, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText(value: profile.offset))
                            Text("dB").font(.system(size: 12, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
                        }
                        .animation(.snappy(duration: 0.2), value: profile.offset)
                    }
                    .frame(minHeight: 26)   // room for Reset, so the row doesn't grow when it shows
                    .animation(.snappy(duration: 0.2), value: atDefault)
                    .help("How loud a full-scale signal is at maximum volume, in dB(A). The dot on the wheel is the default for \(profile.kind.label.lowercased()).")
                    ValueWheel(value: $profile.offset, range: 40...140, step: 0.5, marker: profile.kind.defaultOffset)
                    if model.device?.uid == profile.uid {
                        Divider()
                        VolumeSourceRow()
                    }
                }
                if GameHub.isGameHubAudio(name: profile.name, transport: profile.transport),
                   model.gameHub.everSeen || model.gameHub.state != .absent {
                    GameHubCard()
                }
            }
            .padding(12)
        }
        .onChange(of: profile.kind) { _, kind in
            if !profile.calibrated { profile.offset = kind.defaultOffset }
        }
        .onChange(of: profile.offset) { _, offset in
            // A hand-tuned value is remembered as such, so new defaults never overwrite it.
            profile.calibrated = offset != profile.kind.defaultOffset
        }
        .onChange(of: profile) { scheduleSave() }
        .onAppear { model.statsDevice = profile.uid }
        .onDisappear {
            save()
            if model.statsDevice == profile.uid { model.statsDevice = nil }
        }
    }

    private var atDefault: Bool { profile.offset == profile.kind.defaultOffset }

    private var builtInSpeakers: Bool {
        DeviceProfile.guessKind(name: profile.name, transport: profile.transport) == .macSpeakers
    }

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

/// Speakers or headphones, as a sliding switch: the accent thumb sits under the chosen icon. Like the
/// D W M tabs, the other side gets a grey pill under the pointer that joins the thumb, and the icons
/// are masked rather than recoloured, so they change colour exactly where the thumb is.
private struct KindSwitch: View {
    @Binding var kind: DeviceKind
    /// What the speaker side means for this device (the Mac's own, or external).
    let speakers: DeviceKind
    /// The side under the pointer: true = headphones.
    @State private var hovered: Bool?
    @Environment(\.colorScheme) private var scheme

    private static let half: CGFloat = 34
    private static let inset: CGFloat = 3
    private static let height: CGFloat = 32

    var body: some View {
        let headphones = kind == .headphones
        let hoverOther = hovered.map { $0 != headphones } ?? false
        ZStack(alignment: .topLeading) {
            Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.12 : 0.065))
            if hoverOther {
                // Both halves are always neighbours, so the hover pill always joins the thumb.
                Self.pill(from: 0, halves: 2)
                    .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.14 : 0.09))
                    .transition(.opacity)
            }
            Self.pill(from: headphones ? 1 : 0).foregroundStyle(Theme.accent)
            icons(.secondary)
            icons(.primary).mask(alignment: .topLeading) {
                if hoverOther { Self.pill(from: headphones ? 0 : 1) }
            }
            icons(.white).mask(alignment: .topLeading) { Self.pill(from: headphones ? 1 : 0) }
            HStack(spacing: 0) {
                side(false)
                side(true)
            }
            .padding(Self.inset)
        }
        .frame(width: Self.half * 2 + Self.inset * 2, height: Self.height)
        .animation(.spring(response: 0.3, dampingFraction: 0.78), value: headphones)
        .animation(.snappy(duration: 0.2), value: hovered)
    }

    private func icons(_ style: Color) -> some View {
        HStack(spacing: 0) {
            Image(systemName: speakers.symbol).frame(width: Self.half, height: Self.height - Self.inset * 2)
            Image(systemName: DeviceKind.headphones.symbol).frame(width: Self.half, height: Self.height - Self.inset * 2)
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(style)
        .padding(Self.inset)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// One half's click and hover area.
    private func side(_ isHeadphones: Bool) -> some View {
        let target: DeviceKind = isHeadphones ? .headphones : speakers
        let label = isHeadphones ? "Headphones" : "Speakers"
        return Color.clear
            .frame(width: Self.half, height: Self.height - Self.inset * 2)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hovered = isHeadphones } else if hovered == isHeadphones { hovered = nil }
            }
            .onTapGesture { kind = target }
            .help(label)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(kind == target ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { kind = target }
    }

    /// A pill over `halves` halves, starting at half `from`.
    private static func pill(from: Int, halves: Int = 1) -> some View {
        Capsule()
            .frame(width: half * CGFloat(halves), height: height - inset * 2)
            .offset(x: inset + half * CGFloat(from), y: inset)
    }
}

/// What the estimate takes as the device's volume, and where that comes from.
private struct VolumeSourceRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let v = model.volume
        HStack {
            Text("Volume")
            Spacer()
            Text(value(v)).foregroundStyle(.secondary).monospacedDigit()
        }
        .help(note(v))
    }

    private func value(_ v: VolumeInfo) -> String {
        if v.source == .fixed || (v.source == .hardware && model.gameHub.attenuation == nil) { return "Unknown" }
        if v.muted { return "Muted" }
        guard let db = v.decibels else { return "Off" }
        let text = db > -0.5 ? "Full" : "−\(Int((-db).rounded())) dB"
        return v.source == .typicalCurve ? "≈ " + text : text
    }

    private func note(_ v: VolumeInfo) -> String {
        switch v.source {
        case .macOS: "From macOS."
        case .typicalCurve: "This device doesn't report how its volume maps to dB, so a typical curve is assumed."
        case .hardware: model.gameHub.attenuation == nil
            ? "Decibel doesn't know the GameHub's level yet. Change it once, here, with the keys or on the box."
            : "Set on the GameHub."
        case .fixed: "Decibel can't see this device's volume, so it assumes full volume. Readings may be too high."
        }
    }
}

/// The Arctis Nova Pro Omni's base station: its state and the volume keys.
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
                    .help("GameHub: \(status(hub.state).lowercased())")
                Spacer()
                Text("Volume keys").foregroundStyle(.secondary)
                Toggle("Volume keys", isOn: $model.gameHubKeys)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.accent)
                    .help("The keyboard's volume keys change the headset's volume, which macOS can't. Hold Option and Shift for small steps.")
            }
            if model.volumeKeysNeedAccess {
                HStack {
                    Text("Needs Accessibility access")
                    Spacer()
                    Button("Allow…") { VolumeKeys.openAccessibilitySettings() }.buttonStyle(.pill(.prominent))
                }
            }
            if hub.otherControllerRunning {
                Label("Quit and remove ArctisVolum", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("ArctisVolum is running. While it is, Decibel leaves the volume keys and start-up level to it.")
            }
        }
    }

    private func status(_ s: GameHub.State) -> String {
        switch s {
        case .absent: "Not connected"
        case .checking: "Connecting…"
        case .ready: "Connected"
        case .notResponding: "Not answering"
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
