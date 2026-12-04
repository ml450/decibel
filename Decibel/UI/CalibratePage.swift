import SwiftUI

/// Getting a headset's offset right. Wired headphones on the Mac's jack are worked out from their model
/// and become the reference; any other headset is matched against that reference by ear.
struct CalibratePage: View {
    @Environment(AppModel.self) private var model
    let uid: String

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Calibrate")
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let profile = model.profiles[uid] {
                    if Self.isWired(profile) {
                        ReferencePicker(profile: profile)
                    } else {
                        MatchCard(profile: profile)
                    }
                }
            }
            .padding(12)
        }
    }

    /// Headphones on the Mac's own jack: the only ones whose level follows from a spec sheet.
    static func isWired(_ profile: DeviceProfile) -> Bool {
        profile.transport == .builtIn && profile.kind == .headphones
    }
}

/// Which wired headphones these are; picking one sets the offset it works out to.
private struct ReferencePicker: View {
    @Environment(AppModel.self) private var model
    let profile: DeviceProfile

    var body: some View {
        Card {
            Text("Model").font(Theme.cardHeading).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(Array(ReferenceHeadphones.allCases.enumerated()), id: \.element) { index, headphones in
                    if index > 0 { Divider() }
                    row(headphones)
                }
            }
            Text("The level follows from the maker's figures. Other headsets are then matched against these by ear.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ headphones: ReferenceHeadphones) -> some View {
        let chosen = model.calibrationReference == CalibrationReference(uid: profile.uid, model: headphones)
        return Button {
            model.setCalibratedOffset(headphones.offset, for: profile.uid)
            model.calibrationReference = CalibrationReference(uid: profile.uid, model: headphones)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(headphones.name).font(.system(size: 13))
                    Text(headphones.basis).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text("\(Format.wheelValue(headphones.offset)) dB").font(.system(size: 13)).monospacedDigit()
                    .foregroundStyle(.secondary)
                Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .opacity(chosen ? 1 : 0)
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One earcup of the reference on one ear, one of this headset on the other, soft noise in both: turn the
/// wheel until they're equally loud, then again with the ears swapped. Ears tell left from right to about a
/// dB, far better than they remember a level, so this lands close to the reference's own accuracy.
private struct MatchCard: View {
    @Environment(AppModel.self) private var model
    let profile: DeviceProfile

    @State private var player = MatchPlayer()
    /// 0: not started, 1: reference on the left ear, 2: on the right.
    @State private var phase = 0
    @State private var firstPass: Double?
    @State private var value: Double = 100
    @State private var problem: String?
    @State private var timer: Timer?

    var body: some View {
        if let reference = model.calibrationReference, let refProfile = model.profiles[reference.uid] {
            let devices = OutputDeviceMonitor.outputDevices()
            if let refDevice = devices.first(where: { $0.uid == reference.uid }),
               let device = devices.first(where: { $0.uid == profile.uid }) {
                matching(refProfile: refProfile, refDevice: refDevice, device: device)
            } else {
                note("Connect both \(refProfile.displayName) and \(profile.displayName) to this Mac.")
            }
        } else {
            note("First open your wired headphones (on the Mac's headphone jack), click Calibrate and pick their model. This headset is then matched against them.")
        }
    }

    private func note(_ text: String) -> some View {
        Card {
            Text(text).font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func matching(refProfile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) -> some View {
        let ref = refProfile.displayName, this = profile.displayName
        Card {
            Text(instruction(ref: ref, this: this))
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .animation(.smooth(duration: 0.2), value: phase)
            if phase > 0 {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Offset").font(Theme.cardHeading).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(Format.wheelValue(value))
                            .font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                            .contentTransition(.numericText(value: value))
                        Text("dB").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .animation(.snappy(duration: 0.2), value: value)
                    Text(problem ?? "Turn up if \(this) sounds louder.")
                        .font(.caption).foregroundStyle(problem == nil ? Color.secondary : Theme.loud)
                }
                ValueWheel(value: $value, range: 40...140, step: 0.5, marker: profile.offset)
            }
            HStack(spacing: 8) {
                if phase > 0 {
                    Button("Stop") { finish(save: false) }
                        .buttonStyle(.pill(.normal, wide: true))
                }
                Button(phase == 0 ? "Start" : phase == 1 ? "Swap Ears" : "Save") {
                    advance(refProfile: refProfile, refDevice: refDevice, device: device)
                }
                .buttonStyle(.pill(.prominent, wide: true))
            }
        }
        .onChange(of: value) { update(refProfile: refProfile, refDevice: refDevice, device: device) }
        .onDisappear { finish(save: false) }
    }

    private func instruction(ref: String, this: String) -> String {
        switch phase {
        case 0: "Put one earcup of \(ref) on one ear and one of \(this) on the other. Soft noise plays in both; you make them equally loud."
        case 1: "\(ref) on your left ear, \(this) on your right. Turn the wheel until both ears sound equally loud."
        default: "Now swap: \(ref) on your right ear, \(this) on your left, and match them again."
        }
    }

    private func advance(refProfile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) {
        switch phase {
        case 0:
            value = profile.offset
            guard player.start(devices: [refDevice.id, device.id]) else {
                problem = "Couldn't play through both. Check they're connected."
                return
            }
            model.calibrating = true
            phase = 1
            update(refProfile: refProfile, refDevice: refDevice, device: device)
            // Volumes can change while matching (the GameHub's wheel); follow them.
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                MainActor.assumeIsolated { update(refProfile: refProfile, refDevice: refDevice, device: device) }
            }
        case 1:
            firstPass = value
            phase = 2
            update(refProfile: refProfile, refDevice: refDevice, device: device)
        default:
            finish(save: true)
        }
    }

    /// Sets both noises: the reference at about 70 dB, this headset where the wheel's offset says it
    /// would be just as loud. Equal in the ears means the wheel shows this headset's offset.
    private func update(refProfile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) {
        guard phase > 0, player.gains.count == 2 else { return }
        let refVolume = model.volumeInfo(for: refDevice), volume = model.volumeInfo(for: device)
        guard let refDB = refVolume.decibels, let db = volume.decibels, !refVolume.muted, !volume.muted else {
            player.gains.forEach { $0.left = 0; $0.right = 0 }
            problem = "Turn up and unmute both."
            return
        }
        let refGain = 70 - refProfile.offset - refDB - MatchPlayer.noiseLevel
        let gain = refGain + (refProfile.offset + refDB) - (value + db)
        // Never near clipping: past this, turn that headset's own volume up instead.
        let ceiling = -15 - MatchPlayer.noiseLevel   // noise peaks ~12 dB over its level
        problem = gain > ceiling ? "Turn \(profile.displayName) up a little." : refGain > ceiling ? "Turn \(refProfile.displayName) up a little." : nil
        let r = Float(pow(10, min(refGain, ceiling) / 20)), x = Float(pow(10, min(gain, ceiling) / 20))
        let refLeft = phase == 1
        player.gains[0].left = refLeft ? r : 0
        player.gains[0].right = refLeft ? 0 : r
        player.gains[1].left = refLeft ? 0 : x
        player.gains[1].right = refLeft ? x : 0
    }

    private func finish(save: Bool) {
        timer?.invalidate()
        timer = nil
        player.stop()
        model.calibrating = false
        if save, let first = firstPass {
            let offset = ((first + value) / 2 * 2).rounded() / 2
            model.setCalibratedOffset(offset, for: profile.uid)
            model.page = .device(profile.uid)
            model.backPage = .home
        }
        phase = 0
        firstPass = nil
    }
}
