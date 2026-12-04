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
    @State private var editingName = false
    @State private var nameDraft = ""
    @FocusState private var nameFocused: Bool
    /// A click outside the name field ends the rename: clicking empty space in the panel doesn't take the
    /// focus away from a text field on macOS, so the cursor would otherwise stay.
    @State private var nameHovered = false
    @State private var clickAway = EventWatcher()

    init(profile: DeviceProfile) {
        _profile = State(initialValue: profile)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Device")
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    // The icon is the switch: click it to flip between speakers and headphones. The Mac's
                    // own speakers are what they are.
                    if builtInSpeakers && profile.kind == .macSpeakers {
                        DeviceIcon(symbol: profile.symbol, size: 34)
                    } else {
                        KindIcon(kind: $profile.kind, speakers: builtInSpeakers ? .macSpeakers : .externalSpeakers,
                                 symbol: profile.symbol)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        name
                        Text("\(profile.kind.label) · \(profile.transport.label)")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .contentTransition(.opacity)
                            .animation(.smooth(duration: 0.2), value: profile.kind)
                    }
                    Spacer(minLength: 8)
                }
                .padding(.bottom, 2)
                // How loud it's been first; the setting behind the numbers below it.
                if model.devicesEverUsed.contains(profile.uid) || model.device?.uid == profile.uid {
                    LevelsCard(summary: model.deviceSummary, device: profile.uid)
                }
                Card {
                    // Laid out like Average: heading, the value big under it, then a caption line.
                    VStack(alignment: .leading, spacing: 0) {
                        // Reset sits by the heading, where it stays put whatever the value's width.
                        HStack(spacing: 6) {
                            Text("Offset").font(Theme.cardHeading).foregroundStyle(.secondary)
                            if !atDefault {
                                Button {
                                    profile.offset = profile.kind.defaultOffset
                                    profile.calibrated = false
                                } label: {
                                    Image(systemName: "arrow.counterclockwise").font(.system(size: 11, weight: .bold))
                                }
                                .buttonStyle(IconButton())
                                .help("Reset to \(Format.wheelValue(profile.kind.defaultOffset)) dB, the default for \(profile.kind.label.lowercased())")
                                .accessibilityLabel("Reset offset")
                                .transition(.opacity.combined(with: .scale(scale: 0.6)))
                            }
                        }
                        .animation(.snappy(duration: 0.2), value: atDefault)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(Format.wheelValue(profile.offset))
                                .font(.system(size: 30, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .contentTransition(.numericText(value: profile.offset))
                            Text("dB").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        }
                        .animation(.snappy(duration: 0.2), value: profile.offset)
                    }
                    .help("How loud a full-scale signal is at maximum volume, in dB(A). The dot on the wheel is the default for \(profile.kind.label.lowercased()).")
                    // The volume the estimate uses, like the line under Average.
                    if model.device?.uid == profile.uid {
                        VolumeCaption().padding(.top, -6)
                    }
                    ValueWheel(value: $profile.offset, range: 40...140, step: 0.5, marker: profile.kind.defaultOffset)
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
            if editingName { commitName() }
            save()
            if model.statsDevice == profile.uid { model.statsDevice = nil }
        }
    }

    /// Double-click the name to rename it (here in Decibel; Return keeps it, Esc cancels, empty restores it).
    @ViewBuilder
    private var name: some View {
        if editingName {
            TextField(profile.name, text: $nameDraft)
                .textFieldStyle(.plain)
                .font(.headline)
                .modifier(RenameField())
                .focused($nameFocused)
                .onSubmit { commitName() }
                .onExitCommand { clickAway.stop(); editingName = false }
                .onChange(of: nameFocused) { _, focused in
                    if !focused, editingName { commitName() }   // clicking elsewhere keeps the name
                }
                .onHover { nameHovered = $0 }
                .onDisappear { clickAway.stop() }
        } else {
            Text(profile.displayName).font(.headline).lineLimit(1)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { startRename() }
                .contextMenu {
                    Button("Rename") { startRename() }
                    if profile.customName != nil {
                        Button("Use “\(profile.name)”") { profile.customName = nil }
                    }
                }
                .help("Double-click to rename")
        }
    }

    private func startRename() {
        nameDraft = profile.displayName
        editingName = true
        DispatchQueue.main.async { nameFocused = true }
        clickAway.start([.leftMouseDown, .rightMouseDown]) { event in
            if !nameHovered { DispatchQueue.main.async { if editingName { commitName() } } }
            return event
        }
    }

    private func commitName() {
        clickAway.stop()
        editingName = false
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.customName = trimmed.isEmpty || trimmed == profile.name ? nil : trimmed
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

/// The device icon, doubling as the speakers/headphones switch: a click flips it (the symbol morphs),
/// and a small swap badge shows under the pointer.
private struct KindIcon: View {
    @Binding var kind: DeviceKind
    /// What the speaker side means for this device (the Mac's own, or external).
    let speakers: DeviceKind
    let symbol: String
    @State private var hovering = false

    var body: some View {
        let other: DeviceKind = kind == .headphones ? speakers : .headphones
        Button { kind = other } label: {
            DeviceIcon(symbol: symbol, size: 34)
                .brightness(hovering ? 0.05 : 0)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 15, height: 15)
                        .background(Circle().fill(.white))
                        .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                        .offset(x: 4, y: 4)
                        .scaleEffect(hovering ? 1 : 0.4)
                        .opacity(hovering ? 1 : 0)
                }
        }
        .buttonStyle(PressScale())
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.18), value: hovering)
        .help("\(kind.label). Click to switch to \(other.label.lowercased()).")
        .accessibilityLabel("Type: \(kind.label)")
        .accessibilityHint("Switches to \(other.label.lowercased())")
    }
}

/// A bare symbol: grey, brighter under the pointer, dimmer while pressed.
private struct IconButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration)
    }

    private struct IconButtonBody: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

/// Shrinks a touch while pressed.
private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

/// What the estimate takes as the device's volume, and where that comes from: "🔊 −28 dB · Set on the GameHub".
private struct VolumeCaption: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let v = model.volume
        let unknown = v.source == .fixed || (v.source == .hardware && model.gameHub.attenuation == nil)
        HStack(spacing: 5) {
            Image(systemName: v.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            Text(unknown ? "Volume unknown" : value(v)).monospacedDigit()
                .contentTransition(.numericText())
            Text("·").foregroundStyle(.tertiary)
            Text(source(v, unknown: unknown))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.snappy(duration: 0.2), value: v.decibels)
        .help(note(v))
    }

    private func value(_ v: VolumeInfo) -> String {
        if v.muted { return "Muted" }
        guard let db = v.decibels else { return "Off" }
        let text = db > -0.5 ? "Full volume" : "-\(Int((-db).rounded())) dB"   // a short dash reads better here
        return v.source == .typicalCurve ? "≈ " + text : text
    }

    private func source(_ v: VolumeInfo, unknown: Bool) -> String {
        switch v.source {
        case .macOS: "From macOS"
        case .typicalCurve: "Typical curve"
        case .hardware: unknown ? "Change it once to set it" : "GameHub"
        case .fixed: "Assumed full"
        }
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
                    Button("Allow") { VolumeKeys.openAccessibilitySettings() }.buttonStyle(.pill(.prominent))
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
