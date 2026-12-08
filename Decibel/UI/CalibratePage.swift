import AppKit
import SwiftUI

/// The Calibrate tab: matching a headset against one you trust. The reference sits on top, the headset
/// to calibrate under it; each is a row of headsets you page through (arrows, a swipe, or a click on the
/// one peeking at the side). Wired headphones pick their model in their tile and get their offset from
/// the spec sheet.
struct CalibratePage: View {
    @Environment(AppModel.self) private var model

    @State private var referenceUID: String?
    @State private var targetUID: String?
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
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear(perform: setUp)
        // The tab stays laid out, so a device page's Calibrate button arrives here as a change.
        .onChange(of: model.calibratePreselect) { applyPreselect() }
    }

    /// Connected headsets: only those can play the noise.
    private var headsets: [DeviceProfile] {
        model.profiles.values.filter { $0.kind == .headphones && !$0.hidden && isConnected($0.uid) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private func isConnected(_ uid: String) -> Bool { model.connectedUIDs.contains(uid) || model.device?.uid == uid
        || model.jackPluggedIn(uid) }

    /// The jack's profiles are one device: they can't both play, so they never face each other.
    private func physical(_ uid: String) -> String { model.isJackOutput(uid) ? AppModel.jackBase(uid) : uid }


    private func setUp() {
        guard !started else { return }
        started = true
        let wired = headsets.first { $0.transport == .builtIn }
        // Wired headphones with a known model are the best reference; else the last one used.
        let saved = model.calibrationReference.flatMap { r in headsets.contains { $0.uid == r.uid } ? r : nil }
        referenceUID = saved?.model != nil ? saved?.uid : wired?.uid ?? saved?.uid
        applyPreselect()
        // `--snapshot --page calibrate wired match [pass1|pass2]`: the matching card, for design checks.
        if model.isSnapshot, CommandLine.arguments.contains("match"),
           let other = headsets.first(where: { $0.uid != referenceUID }) {
            queue = [other.uid]
        }
    }

    private func applyPreselect() {
        guard let p = model.calibratePreselect else { return }
        model.calibratePreselect = nil
        guard queue.isEmpty, p != referenceUID, model.profiles[p] != nil else { return }
        targetUID = p
    }

    @State private var cardTop: CGFloat?
    /// From the card's top to the circle's, so its middle meets the Start button's (36 = half the circle).
    private var emptyTop: CGFloat? {
        guard let mid = model.startButtonMidY, let cardTop else { return nil }
        return mid - 36 - cardTop
    }

    @State private var headphoneHover = false
    @State private var headphoneTaps = 0

    @ViewBuilder
    private var choosing: some View {
        let all = headsets
        if Set(all.map { physical($0.uid) }).count < 2 {
            // Fills the tab like the two cards would: the message under the circle, what happens next at the bottom.
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    // A flat circle like Loudness's Start button, the same size and at the same height, so
                    // switching tabs doesn't jump.
                    Image(systemName: "headphones")
                        .font(.system(size: 72 * 0.36, weight: .semibold))
                        .foregroundStyle(Theme.onAccent)
                        // Nothing to do, but alive: brighter and a touch bigger under the pointer, like the
                        // Start button, and a little bounce when clicked.
                        .symbolEffect(.bounce, value: headphoneTaps)
                        .frame(width: 72, height: 72)
                        .background(Circle().fill(Theme.accent))
                        .brightness(headphoneHover ? 0.08 : 0)
                        .scaleEffect(headphoneHover ? 1.04 : 1)
                        .animation(.smooth(duration: 0.3), value: headphoneHover)
                        .contentShape(Circle())
                        .onHover { headphoneHover = $0 }
                        .onTapGesture { headphoneTaps += 1 }
                        .accessibilityHidden(true)
                    // Under the circle, like "Play, or drop a file" under Loudness's; coloured like the player's title and artist.
                    Text("Connect two headsets")
                        .font(.system(size: 15, weight: .semibold))
                }
                Spacer(minLength: 24)
                // Each step on its own soft card, like the device rows; short enough not to make the panel taller.
                VStack(spacing: 6) {
                    IntroStep(number: 1, title: "Connect both headsets") {
                        HStack(spacing: 0) {
                            Text("By ")
                            HoverLink(title: "Bluetooth",
                                      url: URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
                            Text(", cable or USB dongle.")   // the dongle: like SteelSeries' wireless
                        }
                    }
                    IntroStep(number: 2, title: "Pick the headset you trust") { Text("The other one is matched to it.") }
                    IntroStep(number: 3, title: "Match the other by ear") { Text("Turn a wheel until both sound equally loud.") }
                }
            }
            // The circle at the height of Loudness's Start button (both tabs are laid out at once, so its
            // place is known); centred until it is.
            .padding(.top, emptyTop.map { max(12, $0) } ?? 12)
            .padding([.horizontal, .bottom], 8)   // the step cards sit in the card like rows in a list
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: emptyTop == nil ? .center : .top)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(alignment: .topTrailing) {
                HelpButton(label: "Why calibrate?", snapshotArg: "why",
                           text: "Every headset plays at its own loudness. Calibrate teaches Decibel how loud yours is, for accurate dB readings.")
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(PanelView.tabsSpace)).minY } action: { cardTop = $0 }
        } else {
            let ref = all.first { $0.uid == referenceUID } ?? all[0]
            let others = all.filter { physical($0.uid) != physical(ref.uid) }
            let target = others.first { $0.uid == targetUID } ?? others[0]
            fillCard("Reference") {
                HeadsetCarousel(items: all, selected: ref.uid) { uid in
                    referenceUID = uid
                } tile: { p, centred in
                    tile(p, isReference: true, centred: centred)
                }
            }
            fillCard("Calibrate") {
                HeadsetCarousel(items: others, selected: target.uid) { uid in
                    targetUID = uid
                } tile: { p, centred in
                    tile(p, isReference: false, centred: centred)
                }
            }
            Button("Start Calibration") {
                if model.calibrationReference?.uid != ref.uid {
                    model.calibrationReference = CalibrationReference(uid: ref.uid, model: nil)
                }
                referenceUID = ref.uid
                // What's in the jack is the one picked here.
                for uid in [ref.uid, target.uid] where model.isJackOutput(uid) { model.chooseJack(uid) }
                withAnimation(.smooth(duration: 0.3)) { queue = [target.uid] }
            }
            .buttonStyle(.pill(.prominent, wide: true))
        }
    }

    /// The two cards share the tab's height between them, the carousel centred in each.
    private func fillCard(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L(title)).font(Theme.cardHeading).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            content()
            Spacer(minLength: 4)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// A headset as a large tile: icon, name, offset. The wired reference also picks its model here.
    private func tile(_ p: DeviceProfile, isReference: Bool, centred: Bool) -> some View {
        // Every tile is as tall as one with a two-line name and the Ω row, laid out from the top: the icon
        // and name never move between headsets, whatever the name's length; spare room goes below.
        ZStack(alignment: .top) {
            tileContent(symbol: p.symbol, name: "M\nM", offset: "0 dB").hidden()
            tileContent(symbol: p.symbol, name: p.displayName, offset: "\(Format.wheelValue(p.offset)) dB")
        }
        .frame(width: carouselTileWidth)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func tileContent(symbol: String, name: String, offset: String) -> some View {
        VStack(spacing: 6) {
            DeviceIcon(symbol: symbol, size: 64)
            Text(name).font(.system(size: 16, weight: .semibold))
                .multilineTextAlignment(.center).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text(offset).font(.system(size: 13)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

}

private let carouselTileWidth: CGFloat = 190

/// One headset at a time, its neighbours peeking in smaller and fainter at the sides; page with the
/// arrows, a sideways swipe, or a click on a neighbour. Dots under it show where you are.
private struct HeadsetCarousel<Tile: View>: View {
    let items: [DeviceProfile]
    let selected: String
    let select: (String) -> Void
    @ViewBuilder let tile: (DeviceProfile, Bool) -> Tile

    private static var spacing: CGFloat { 170 }

    @State private var drag: CGFloat = 0
    @State private var hovering = false
    @State private var scroll = EventWatcher()
    @State private var swipe: CGFloat = 0
    @State private var swiped = false
    @State private var lastNotch = Date.distantPast
    /// The neighbour under the pointer, which comes forward a little to show it can be clicked.
    @State private var hoveredTile: String?
    @State private var hoveredArrow: String?

    private var index: Int { items.firstIndex { $0.uid == selected } ?? 0 }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                ForEach(Array(items.enumerated()), id: \.element.uid) { i, p in
                    let distance = i - index
                    // Where the tile is right now, in steps from the centre: follows the finger, so sizes
                    // and fades change as you drag rather than only when you let go.
                    let position = CGFloat(distance) + drag / Self.spacing
                    let lifted = hoveredTile == p.uid && distance != 0 && drag == 0
                    let away = min(abs(position), 1) * (lifted ? 0.55 : 1)
                    tile(p, distance == 0)
                        // Always drawn as one flat layer. Otherwise the grey text is see-through to the
                        // glass at rest, but flattened the moment a press or drag adds fade and blur, so
                        // its tone jumped between holding and letting go.
                        .compositingGroup()
                        .scaleEffect(1 - 0.22 * away)
                        .opacity(abs(position) > 1.6 ? 0 : 1 - 0.65 * away)
                        .blur(radius: 1.5 * away)   // the faded neighbours a touch out of focus
                        .offset(x: position * Self.spacing)
                        .zIndex(distance == 0 ? 1 : 0)
                        .allowsHitTesting(abs(distance) <= 1)
                        .onTapGesture { if distance != 0 { go(to: i) } }
                        .onHover { inside in
                            withAnimation(.smooth(duration: 0.3)) {
                                if inside { hoveredTile = p.uid } else if hoveredTile == p.uid { hoveredTile = nil }
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity)
            // The neighbours run out to the card's edge rather than stopping at its padding.
            .padding(.horizontal, 12)
            .clipped()
            .padding(.horizontal, -12)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 6)
                .onChanged { drag = limited($0.translation.width) }
                .onEnded { value in
                    // Past a third of the way, or flicked, it moves on; otherwise it settles back.
                    let travel = limited(value.predictedEndTranslation.width)
                    let step = travel < -Self.spacing / 3 ? 1 : travel > Self.spacing / 3 ? -1 : 0
                    withAnimation(.smooth(duration: 0.35)) {
                        drag = 0
                        if step != 0 { go(to: index + step) }
                    }
                })
            .onHover { inside in
                hovering = inside
                if inside { watchScroll() } else { scroll.stop() }
            }
            .ownsSideSwipes()
            .onDisappear { scroll.stop() }
            // Dots even for a single choice, so both cards read the same.
            if !items.isEmpty {
                HStack(spacing: 14) {
                    arrow("chevron.left", to: index - 1)
                    HStack(spacing: 8) {
                        ForEach(items.indices, id: \.self) { i in
                            Circle().fill(i == index ? Color.primary : Color.secondary.opacity(0.4))
                                .frame(width: 8, height: 8)
                        }
                    }
                    arrow("chevron.right", to: index + 1)
                }
            }
        }
        .animation(.smooth(duration: 0.35), value: selected)
    }

    @ViewBuilder
    private func arrow(_ symbol: String, to i: Int) -> some View {
        Button { go(to: i) } label: {
            Image(systemName: symbol).font(.system(size: 15, weight: .bold))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(hoveredArrow == symbol && items.indices.contains(i) ? .primary : .secondary)
        .scaleEffect(hoveredArrow == symbol && items.indices.contains(i) ? 1.12 : 1)
        .onHover { inside in
            withAnimation(.smooth(duration: 0.3)) {
                if inside { hoveredArrow = symbol } else if hoveredArrow == symbol { hoveredArrow = nil }
            }
        }
        .opacity(items.indices.contains(i) ? 1 : 0.25)
        .allowsHitTesting(items.indices.contains(i))
    }

    /// A drag reaches the next headset and no further; at either end it gives only a little, with
    /// resistance, like an iOS list.
    private func limited(_ x: CGFloat) -> CGFloat {
        let canGo = x < 0 ? index + 1 < items.count : index > 0
        guard canGo else { return x / (1 + abs(x) / 24) }
        return max(-Self.spacing, min(Self.spacing, x))
    }

    private func go(to i: Int) {
        guard items.indices.contains(i) else { return }
        select(items[i].uid)
    }

    /// Two-finger sideways swipes on the trackpad: one step per swipe, momentum ignored.
    private func watchScroll() {
        scroll.start(.scrollWheel) { event in
            guard hovering, event.momentumPhase.isEmpty else { return event }
            if !event.hasPreciseScrollingDeltas {
                // A mouse wheel, any of them (up/down, sideways, a thumb wheel): one headset per spin.
                let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
                let d = abs(dx) >= abs(dy) ? dx : dy
                guard d != 0 else { return event }
                let now = Date()
                if now.timeIntervalSince(lastNotch) > 0.25 { go(to: index + (d < 0 ? 1 : -1)) }
                lastNotch = now
                return nil
            }
            if event.phase == .began { swipe = 0; swiped = false }
            guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) || swipe != 0 else { return event }
            swipe += event.scrollingDeltaX
            if !swiped, abs(swipe) > 30 {
                swiped = true
                go(to: index + (swipe < 0 ? 1 : -1))
            }
            return nil
        }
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

    private var snapshotPhase: Int {
        let args = CommandLine.arguments
        return args.contains("pass2") ? 2 : args.contains("pass1") ? 1 : 0
    }

    private var profile: DeviceProfile? { targets.indices.contains(index) ? model.profiles[targets[index]] : nil }

    var body: some View {
        Group {
            if let profile {
                let devices = model.isSnapshot
                    ? [reference, profile].map { OutputDevice(id: 0, uid: $0.uid, name: $0.name, transport: $0.transport) }
                    // The jack goes by what's plugged into it.
                    : OutputDeviceMonitor.outputDevices().map { d in
                        AppModel.isJack(d) ? OutputDevice(id: d.id, uid: model.currentJack(base: d.uid), name: d.name,
                                                          transport: d.transport) : d
                    }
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
        .onAppear { if model.isSnapshot { phase = snapshotPhase; value = profile?.offset ?? 100 } }
        // No noise from a tab you've left or a closed panel.
        .onChange(of: model.page) { if model.page != .calibrate { finish(save: false) } }
        .onChange(of: model.panelCloses) { finish(save: false) }
        .onDisappear { finish(save: false) }
    }

    @ViewBuilder
    private func matching(profile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) -> some View {
        let ref = reference.displayName, this = profile.displayName
        return VStack(spacing: 10) {
            // What's being calibrated, big, and against what: no doubt which headset the wheel sets.
            Card {
                HStack(spacing: 10) {
                    DeviceIcon(symbol: profile.symbol, size: 40)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(this).font(.system(size: 16, weight: .semibold))
                        Text("Calibrating against \(ref)").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text(phase == 0 ? (targets.count > 1 ? "\(index + 1) of \(targets.count)" : "") : "Pass \(phase) of 2")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(steps(ref: ref, this: this).enumerated()), id: \.offset) { n, step in
                        StepRow(number: n + 1, step: step)
                    }
                }
                .id(phase)
                .transition(.opacity)
                .animation(.smooth(duration: 0.25), value: phase)
            }
            if phase > 0 {
                Card {
                    // Laid out like the Offset card on a device's page: heading, then the value big.
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Offset for \(this)").font(Theme.cardHeading).foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(Format.wheelValue(value))
                                .font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
                                .contentTransition(.numericText(value: value))
                            Text("dB").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        }
                        .animation(.snappy(duration: 0.2), value: value)
                        if let problem {
                            Text(problem).font(.system(size: 12)).foregroundStyle(Theme.loud)
                        }
                    }
                    ValueWheel(value: $value, range: 40...140, step: 0.5, marker: profile.offset)
                }
            }
            HStack(spacing: 8) {
                // Back goes one step back (pass 2 to pass 1 with its value, pass 1 to the setup steps,
                // the setup steps out); Stop leaves at once. Before the sound starts, they're the same.
                Button {
                    withAnimation(.smooth(duration: 0.25)) {
                        switch phase {
                        case 2:
                            phase = 1
                            if let first = firstPass { value = first }
                            firstPass = nil
                        case 1:
                            finish(save: false)
                        default:
                            finish(save: false); done()
                        }
                    }
                    update(profile: profile, refDevice: refDevice, device: device)
                } label: {
                    buttonLabel("Back", "chevron.left")
                }
                // Three across: Back and Stop a set width, the main one takes the rest. All "wide", so
                // they share one height.
                .buttonStyle(.pill(.normal, wide: true))
                .frame(width: phase > 0 ? 92 : nil)
                if phase > 0 {
                    Button {
                        finish(save: false); done()
                    } label: {
                        buttonLabel("Stop", "stop.fill")
                    }
                    .buttonStyle(.pill(.normal, wide: true))
                    .frame(width: 92)
                }
                Button {
                    advance(profile: profile, refDevice: refDevice, device: device)
                } label: {
                    switch phase {
                    case 0: buttonLabel("Start", "play.fill")
                    case 1: buttonLabel("Swap Ears", "arrow.left.arrow.right")
                    default: buttonLabel("Save", "checkmark")
                    }
                }
                .buttonStyle(.pill(.prominent, wide: true))
            }
        }
        .onChange(of: value) { update(profile: profile, refDevice: refDevice, device: device) }
    }

    /// Icon and title centred together (a Label sets aside room for the icon and sits off-centre).
    private func buttonLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
            Text(L(title))
        }
    }

    /// What to do now, one step at a time.
    private func steps(ref: String, this: String) -> [Step] {
        switch phase {
        case 0: [
            Step("Set both to the same volume",
                 text: Text("In \(Image(systemName: "speaker.wave.2.fill")) Sound in the menu bar, select your first headset. Turn the volume down to 0%, then press volume up 6 times on your keyboard. Repeat with your second headset.")),
            Step("Wear one earcup of each", ears: (left: ref, right: this)),
            Step("Press Start", "You'll hear a soft, pulsing noise in both ears."),
        ]
        case 1: [
            Step("Listen for where the sound sits",
             "When both are equally loud, it seems to come from the middle of your head."),
            Step("Turn the wheel to centre it",
             "Louder in your right ear? Go to a higher number. Louder in your left? A lower one."),
            Step("Press Swap Ears", "You'll do it once more with the headsets on the other ears."),
        ]
        default: [
            Step("Swap the headsets", ears: (left: this, right: ref)),
            Step("Centre the sound again",
             "Louder in your left ear? Go to a higher number. Louder in your right? A lower one."),
            Step("Press Save", L("Both rounds are averaged into %@'s offset.", this)),
        ]
        }
    }

    private func advance(profile: DeviceProfile, refDevice: OutputDevice, device: OutputDevice) {
        switch phase {
        case 0:
            value = profile.offset
            guard player.start(devices: [refDevice.id, device.id]) else {
                problem = L("Couldn't play through both. Check they're connected.")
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
            problem = L("Turn up and unmute both.")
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
        problem = excess > 20 ? L("Turn %@ up for a clearer sound.", gain >= refGain ? profile.displayName : reference.displayName) : nil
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

/// One step: a title, and either a line of detail or which headset goes on which ear.
private struct Step {
    let title: String
    var detail: Text? = nil
    var ears: (left: String, right: String)? = nil

    init(_ title: String, _ detail: String) { self.title = L(title); self.detail = Text(L(detail)) }
    init(_ title: String, text: Text) { self.title = title; self.detail = text }
    init(_ title: String, ears: (left: String, right: String)) { self.title = L(title); self.ears = ears }
}

/// "① Title" with its detail under it.
private struct StepRow: View {
    let number: Int
    let step: Step

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.onAccent)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.accent))
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            VStack(alignment: .leading, spacing: 3) {
                Text(step.title).font(.system(size: 14, weight: .semibold))
                if let detail = step.detail {
                    detail.font(.system(size: 13)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let ears = step.ears {
                    ear("r", ears.right, colour: Color(red: 0.86, green: 0.2, blue: 0.2))
                    ear("l", ears.left, colour: Color(white: 0.55))
                }
            }
        }
    }

    /// A small round badge, like the L and R marks inside headphones, then the headset's name.
    /// SF Symbols' lettered circles: the letter is truly centred, and they size with the text.
    private func ear(_ side: String, _ name: String, colour: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "\(side).circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, colour)
            Text(name).foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
    }
}

/// A link in a line of text: accent coloured, lighter under the pointer, with the pointing-hand cursor.
private struct HoverLink: View {
    let title: String
    let url: URL
    @State private var hovering = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Text(L(title))
            .foregroundStyle(Theme.accent)
            .brightness(hovering ? 0.15 : 0)
            .onHover { inside in
                guard inside != hovering else { return }
                hovering = inside
                inside ? NSCursor.pointingHand.push() : NSCursor.pop()
            }
            .onDisappear { if hovering { NSCursor.pop(); hovering = false } }
            .onTapGesture { openURL(url) }
            .animation(.smooth(duration: 0.3), value: hovering)
            .accessibilityAddTraits(.isLink)
    }
}

/// One of the intro's steps: the numbered circle, title and a line under it, on a soft grey card like the
/// device page's header.
private struct IntroStep<Detail: View>: View {
    let number: Int
    let title: String
    @ViewBuilder var detail: Detail
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 10) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.onAccent)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Theme.accent))
            VStack(alignment: .leading, spacing: 1) {
                Text(L(title)).font(.system(size: 13, weight: .semibold))
                detail.font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05)))
    }
}

