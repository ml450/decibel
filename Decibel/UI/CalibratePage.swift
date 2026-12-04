import SwiftUI

/// The Calibrate tab: matching headsets against one you trust. Pick the reference (wired headphones get
/// their offset from the spec sheet), tick the headsets to calibrate, then match each by ear with one
/// earcup of each on.
struct CalibratePage: View {
    @Environment(AppModel.self) private var model

    @State private var referenceUID: String?
    @State private var chosen: Set<String> = []
    /// The headsets being matched, in order; empty while choosing.
    @State private var queue: [String] = []
    @State private var started = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let ref = referenceUID, !queue.isEmpty, let refProfile = model.profiles[ref] {
                MatchSession(reference: refProfile, targets: queue) {
                    withAnimation(.smooth(duration: 0.3)) { queue = [] }
                }
                .transition(.opacity)
            } else {
                choosing.transition(.opacity)
            }
        }
        .padding(12)
        .onAppear(perform: setUp)
        // The tab stays laid out, so a device page's Calibrate button arrives here as a change.
        .onChange(of: model.calibratePreselect) { applyPreselect() }
    }

    /// Connected headsets: only those can play the noise.
    private var headsets: [DeviceProfile] {
        model.profiles.values.filter { $0.kind == .headphones && !$0.hidden && isConnected($0.uid) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private func isConnected(_ uid: String) -> Bool { model.connectedUIDs.contains(uid) || model.device?.uid == uid }

    private func setUp() {
        guard !started else { return }
        started = true
        let wired = headsets.first { $0.transport == .builtIn }
        // Wired headphones with a known model are the best reference; else the last one used.
        let saved = model.calibrationReference.flatMap { r in headsets.contains { $0.uid == r.uid } ? r : nil }
        referenceUID = saved?.model != nil ? saved?.uid : wired?.uid ?? saved?.uid
        applyPreselect()
    }

    private func applyPreselect() {
        guard let p = model.calibratePreselect else { return }
        model.calibratePreselect = nil
        guard queue.isEmpty, p != referenceUID, model.profiles[p] != nil else { return }
        chosen.insert(p)
    }

    @ViewBuilder
    private var choosing: some View {
        if headsets.count < 2 {
            Card {
                Text("Connect at least two headsets: one you trust, and one to calibrate.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            // Two columns, like picking items side by side: the one you trust on the left, the ones to
            // match on the right.
            let others = headsets.filter { $0.uid != referenceUID }
            Card {
                HStack(alignment: .top, spacing: 0) {
                    column("Reference") {
                        ForEach(headsets, id: \.uid) { p in
                            tile(p, selected: referenceUID == p.uid, symbol: "largecircle.fill.circle", empty: "circle") {
                                withAnimation(.snappy(duration: 0.2)) {
                                    referenceUID = p.uid
                                    chosen.remove(p.uid)
                                }
                            }
                        }
                    }
                    Divider().padding(.horizontal, 10)
                    column("Calibrate") {
                        ForEach(others, id: \.uid) { p in
                            let ticked = chosen.contains(p.uid)
                            tile(p, selected: ticked, symbol: "checkmark.square.fill", empty: "square") {
                                withAnimation(.snappy(duration: 0.2)) {
                                    if ticked { chosen.remove(p.uid) } else { chosen.insert(p.uid) }
                                }
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)   // the divider would stretch it to the tab's height
                if let ref = referenceUID, let p = model.profiles[ref], p.transport == .builtIn {
                    Divider()
                    modelRow(p)
                }
            }
            let ready = targets
            Button(ready.count > 1 ? "Start · \(ready.count) headsets" : "Start") {
                guard let ref = referenceUID else { return }
                if model.calibrationReference?.uid != ref {
                    model.calibrationReference = CalibrationReference(uid: ref, model: nil)
                }
                withAnimation(.smooth(duration: 0.3)) { queue = ready }
            }
            .buttonStyle(.pill(.prominent, wide: true))
            .disabled(ready.isEmpty || !(referenceUID.map(isConnected) ?? false))
        }
    }

    /// Ticked, connected and not the reference, in list order.
    private var targets: [String] {
        headsets.map(\.uid).filter { chosen.contains($0) && $0 != referenceUID && isConnected($0) }
    }

    private func column(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.cardHeading).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A headset as a large tile: icon, name, offset; tinted with the accent when picked.
    private func tile(_ p: DeviceProfile, selected: Bool, symbol: String, empty: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                DeviceIcon(symbol: p.symbol, size: 40)
                Text(p.displayName).font(.system(size: 13, weight: .medium))
                    .multilineTextAlignment(.center).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(Format.wheelValue(p.offset)) dB").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12).padding(.horizontal, 6)
            .background(selected ? Theme.accent.opacity(0.16) : Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .topTrailing) {
                Image(systemName: selected ? symbol : empty)
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Theme.accent : Color.secondary.opacity(0.6))
                    .padding(7)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    /// Wired headphones: which model they are sets their offset from the spec sheet.
    private func modelRow(_ p: DeviceProfile) -> some View {
        let current = model.calibrationReference?.uid == p.uid ? model.calibrationReference?.model : nil
        return HStack {
            Text("Model").font(.system(size: 13))
            Spacer()
            Menu {
                ForEach(ReferenceHeadphones.allCases) { h in
                    Button("\(h.name) · \(Format.wheelValue(h.offset)) dB") {
                        model.setCalibratedOffset(h.offset, for: p.uid)
                        model.calibrationReference = CalibrationReference(uid: p.uid, model: h)
                    }
                }
                Divider()
                Button("Other · keep \(Format.wheelValue(p.offset)) dB") {
                    model.calibrationReference = CalibrationReference(uid: p.uid, model: nil)
                }
            } label: {
                Text(current?.name ?? "Other")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .frame(minHeight: 30)
    }
}

/// One earcup of the reference on one ear, one of the headset on the other, pulsed noise in both: turn the
/// wheel until the sound sits in the middle, then again with the ears swapped. Ears tell left from right to
/// about a dB, far better than they remember a level. Goes through the ticked headsets one by one.
private struct MatchSession: View {
    @Environment(AppModel.self) private var model
    let reference: DeviceProfile
    let targets: [String]
    let done: () -> Void

    @State private var index = 0
    @State private var player = MatchPlayer()
    /// 0: not started, 1: reference on the left ear, 2: on the right.
    @State private var phase = 0
    @State private var firstPass: Double?
    @State private var value: Double = 100
    @State private var problem: String?
    @State private var timer: Timer?

    private var profile: DeviceProfile? { targets.indices.contains(index) ? model.profiles[targets[index]] : nil }

    var body: some View {
        Group {
            if let profile {
                let devices = OutputDeviceMonitor.outputDevices()
                if let refDevice = devices.first(where: { $0.uid == reference.uid }),
                   let device = devices.first(where: { $0.uid == profile.uid }) {
                    matching(profile: profile, refDevice: refDevice, device: device)
                } else {
                    Card {
                        Text("Connect both \(reference.displayName) and \(profile.displayName) to this Mac.")
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Back") { finish(save: false); done() }.buttonStyle(.pill(.normal, wide: true))
                    }
                }
            }
        }
        // No noise from a tab you've left or a closed panel.
        .onChange(of: model.page) { if model.page != .calibrate { finish(save: false) } }
        .onChange(of: model.panelCloses) { finish(save: false) }
        .onDisappear { finish(save: false) }
    }

    @ViewBuilder
    private func matching(profile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) -> some View {
        let ref = reference.displayName, this = profile.displayName
        Card {
            HStack {
                Text(this).font(Theme.cardHeading).foregroundStyle(.secondary)
                Spacer()
                if targets.count > 1 {
                    Text("\(index + 1) of \(targets.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Text(instruction(ref: ref, this: this))
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .animation(.smooth(duration: 0.2), value: phase)
            if phase > 0 {
                VStack(alignment: .leading, spacing: 0) {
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
                Button(phase == 0 ? "Back" : "Stop") { finish(save: false); done() }
                    .buttonStyle(.pill(.normal, wide: true))
                Button(phase == 0 ? "Start" : phase == 1 ? "Swap Ears" : "Save") {
                    advance(profile: profile, refDevice: refDevice, device: device)
                }
                .buttonStyle(.pill(.prominent, wide: true))
            }
        }
        .onChange(of: value) { update(profile: profile, refDevice: refDevice, device: device) }
    }

    private func instruction(ref: String, this: String) -> String {
        switch phase {
        case 0: "Put one earcup of \(ref) on one ear and one of \(this) on the other. Pulsed noise plays in both; you make them equally loud."
        case 1: "\(ref) on your left ear, \(this) on your right. Turn the wheel until the sound sits in the middle of your head."
        default: "Now swap: \(ref) on your right ear, \(this) on your left, and centre it again."
        }
    }

    private func advance(profile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) {
        switch phase {
        case 0:
            value = profile.offset
            guard player.start(devices: [refDevice.id, device.id]) else {
                problem = "Couldn't play through both. Check they're connected."
                return
            }
            model.calibrating = true
            phase = 1
            update(profile: profile, refDevice: refDevice, device: device)
            // Volumes can change while matching (the GameHub's wheel); follow them.
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                MainActor.assumeIsolated { update(profile: profile, refDevice: refDevice, device: device) }
            }
        case 1:
            firstPass = value
            phase = 2
            update(profile: profile, refDevice: refDevice, device: device)
        default:
            finish(save: true)
            if index + 1 < targets.count {
                withAnimation(.smooth(duration: 0.3)) { index += 1 }
            } else {
                done()
            }
        }
    }

    /// Sets both noises: the reference at about 70 dB, the headset where the wheel's offset says it would
    /// be just as loud. Equal in the ears means the wheel shows the headset's offset.
    private func update(profile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) {
        guard phase > 0, player.gains.count == 2 else { return }
        let refVolume = model.volumeInfo(for: refDevice), volume = model.volumeInfo(for: device)
        guard let refDB = refVolume.decibels, let db = volume.decibels, !refVolume.muted, !volume.muted else {
            player.gains.forEach { $0.left = 0; $0.right = 0 }
            problem = "Turn up and unmute both."
            return
        }
        let refOffset = model.profiles[reference.uid]?.offset ?? reference.offset
        var refGain = 70 - refOffset - refDB - MatchPlayer.noiseLevel
        var gain = refGain + (refOffset + refDB) - (value + db)
        // If either would come near clipping, both go down together: the match only depends on the
        // difference between them, so the result stays right, just at a softer level. (Capping one alone
        // made it quieter than the wheel assumed and pushed the answer off.)
        let ceiling = -15 - MatchPlayer.noiseLevel   // noise peaks ~12 dB over its level
        let excess = max(refGain, gain) - ceiling
        if excess > 0 { refGain -= excess; gain -= excess }
        // Only when it's getting hard to hear: ask for the one holding it back to be turned up.
        problem = excess > 20 ? "Turn \(gain >= refGain ? profile.displayName : reference.displayName) up for a clearer sound." : nil
        let r = Float(pow(10, refGain / 20)), x = Float(pow(10, gain / 20))
        let refLeft = phase == 1
        player.gains[0].left = refLeft ? r : 0
        player.gains[0].right = refLeft ? 0 : r
        player.gains[1].left = refLeft ? 0 : x
        player.gains[1].right = refLeft ? x : 0
    }

    private func finish(save: Bool) {
        timer?.invalidate()
        timer = nil
        if player.isPlaying { player.stop() }
        model.calibrating = false
        if save, let first = firstPass, let uid = profile?.uid {
            model.setCalibratedOffset(((first + value) / 2 * 2).rounded() / 2, for: uid)
        }
        phase = 0
        firstPass = nil
        problem = nil
    }
}
