import SwiftUI

/// Back-button header used by the panel's sub-pages.
struct PageHeader: View {
    @Environment(AppModel.self) private var model
    let title: String

    var body: some View {
        ZStack {
            Text(title).font(.headline)
            HStack {
                Button { model.goBack() } label: {
                    Label("Back", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Theme.accent)
                .keyboardShortcut(.cancelAction)
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

struct DeviceEditPage: View {
    @Environment(AppModel.self) private var model
    @State private var profile: DeviceProfile

    init(profile: DeviceProfile) {
        _profile = State(initialValue: profile)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Device")
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    DeviceIcon(symbol: profile.symbol, size: 32)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(profile.name).font(.headline)
                        Text(profile.transport.label).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Card {
                    Picker("Type", selection: $profile.kind) {
                        ForEach(DeviceKind.allCases) { Text($0.label).tag($0) }
                    }
                    .onChange(of: profile.kind) { _, kind in
                        if !profile.calibrated { profile.offset = kind.defaultOffset }
                    }
                    HStack(alignment: .firstTextBaseline) {
                        Text("Offset")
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
                    ValueWheel(value: $profile.offset, range: 40...140, step: 0.5, marker: profile.kind.defaultOffset)
                    Text("Estimated dB(A) for a full-scale signal at maximum volume. "
                         + (profile.calibrated ? "Custom value." : "Default for \(profile.kind.label.lowercased()): \(Int(profile.kind.defaultOffset)) dB."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
            .padding(14)
            Divider()
            HStack {
                Button("Reset to Default") {
                    profile.offset = profile.kind.defaultOffset
                    profile.calibrated = false
                }
                Spacer()
                Button("Save") {
                    // A hand-tuned value is remembered as such, so new defaults never overwrite it.
                    profile.calibrated = profile.offset != profile.kind.defaultOffset
                    model.save(profile)
                    model.reloadStats()
                    model.page = .home
                }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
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
        if let note = note(v) {
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func value(_ v: VolumeInfo) -> String {
        if v.muted { return "Muted" }
        guard let db = v.decibels else { return "Off" }
        let text = db > -0.5 ? "Full" : "−\(Int((-db).rounded())) dB"
        return v.source == .typicalCurve ? "≈ " + text : text
    }

    private func note(_ v: VolumeInfo) -> String? {
        switch v.source {
        case .macOS: nil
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
            HStack {
                Text("GameHub").font(.system(size: 13, weight: .semibold))
                Spacer()
                Circle().fill(color(hub.state)).frame(width: 7, height: 7)
                Text(status(hub.state)).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text("Volume keys")
                Spacer()
                Toggle("Volume keys", isOn: $model.gameHubKeys)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.accent)
            }
            Text("The keyboard's volume keys change the headset's volume, which macOS can't. Hold Option and Shift for small steps.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.volumeKeysNeedAccess {
                HStack(alignment: .firstTextBaseline) {
                    Text("Allow Decibel under Privacy & Security → Accessibility.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Open") { VolumeKeys.openAccessibilitySettings() }.controlSize(.small)
                }
            }
            if hub.otherControllerRunning {
                Label("ArctisVolum is running. Quit and remove it, so only Decibel sets the headset's volume.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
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
