import AppKit
import SwiftUI

/// Live level as a big number ("56 dB"), coloured green / yellow / red by level; a grey "0 dB" when nothing
/// plays or it's muted.
/// Takes the place of the device icon in both the tile and the wide header.
struct LiveLevel: View {
    @Environment(AppModel.self) private var model
    /// Over the number it gets nervous: it shakes a little, like a bar about to be
    /// deleted, only it's afraid of being muted. A click mutes (it reads 0 dB), and a click on that turns
    /// the sound back on.
    @State private var hovering = false
    @State private var hoverBegan = Date()
    /// Just unmuted: still clickable as muted until the first level comes in (or a moment passes).
    @State private var unmuting = false

    /// Muted (or as good as): its 0 dB is clickable, to unmute.
    private var showsMuted: Bool { unmuting || model.volume.muted || (model.volume.isSilent && model.liveDBFS != nil) }
    /// Nothing playing: "0 dB", with no shake and nothing to click.
    private var showsSilent: Bool { model.liveSPL == nil && !showsMuted }
    private var canMute: Bool { model.volume.hasControl && !model.isSnapshot && !showsSilent }
    private var nervous: Bool { hovering && canMute && (model.liveSPL != nil || model.volume.muted || unmuting) }

    var body: some View {
        TimelineView(.animation(paused: !nervous)) { timeline in
            level
                .offset(nervous ? shake(at: timeline.date) : .zero)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside && !hovering { hoverBegan = Date() }
            hovering = inside
        }
        .onTapGesture {
            guard canMute else { return }
            if model.volume.muted {
                unmuting = true
                Task { try? await Task.sleep(for: .seconds(1.5)); unmuting = false }
            }
            model.toggleMute()
        }
        .onChange(of: model.liveSPL != nil) { _, live in if live { unmuting = false } }
        .accessibilityAddTraits(canMute ? .isButton : [])
        .accessibilityLabel(model.volume.muted ? "Unmute" : "Mute")
        .frame(height: NowPlayingTile.topRow, alignment: .leading)   // same height as the album cover next to it
    }

    /// The bars' wobble, a touch quicker: eases in over the first few tenths of a second.
    private func shake(at date: Date) -> CGSize {
        let elapsed = date.timeIntervalSince(hoverBegan)
        let amount = min(1, elapsed / 0.3)
        let phase = elapsed * 2 * .pi * 2.8
        return CGSize(width: 1.0 * amount * sin(phase), height: 0.35 * amount * sin(phase + .pi / 2))
    }

    private var level: some View {
        // Nothing playing, or muted: a grey 0 dB (a click on it while muted still turns the sound back on).
        let spl = model.liveSPL ?? 0
        return HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(Format.db(spl))
                .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(model.liveSPL == nil ? Color.secondary : Theme.levelColor(spl))
                .contentTransition(.numericText())
            Text("dB").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
        }
        .animation(.snappy, value: Int(spl))
    }
}

/// Compact device tile: icon and live level, name, kind, volume slider.
struct DeviceTile: View {
    @Environment(AppModel.self) private var model
    /// Height of the slider row at the bottom of both tiles.
    static let bottomRow: CGFloat = 22

    var body: some View {
        Card {
            LiveLevel()
            VStack(alignment: .leading, spacing: 1) {
                Text(model.currentProfile?.displayName ?? model.device?.name ?? L("No output device"))
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    // Grows under the pointer like the song title next to it; a click opens its page.
                    .modifier(PlayerLink(enabled: model.currentProfile != nil, isText: true) {
                        if let uid = model.currentProfile?.uid { model.page = .device(uid) }
                    })
                Text(model.currentProfile?.kind.label ?? " ")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if model.volume.hasControl {
                // Just the bar, as long as the player's progress bar beside it, on the same row.
                ThinSlider(value: model.volume.muted ? 0 : model.volume.scalar,
                           onChange: { model.setVolume($0) })
                    .frame(height: Self.bottomRow)
                    .animation(.smooth(duration: 0.35), value: model.volume.muted)   // muting draws it in, unmuting slides it back out
            }
        }
        // Top right, level with the number: Bluetooth on (in the accent) or off (grey).
        // On the player's centre line (its cover and buttons), and in line with the left side's inset.
        .overlay(alignment: .topTrailing) { BluetoothSwitch().padding(.top, 12).padding(.trailing, 17) }
    }
}

/// Turns Bluetooth on and off, and shows which it is.
struct BluetoothSwitch: View {
    @Environment(AppModel.self) private var model
    @State private var on = false
    /// Just switched: what it was set to, until the radio has caught up (it takes a moment).
    @State private var settling: Date?
    @State private var hovering = false

    var body: some View {
        Button {
            let want = !on
            if model.isSnapshot { return }
            // Never cut off the mouse or keyboard without asking.
            if !want, !BluetoothPower.confirmTurningOff() { return }
            guard BluetoothPower.set(want) else { BluetoothPower.openSettings(); return }
            withAnimation(.smooth(duration: 0.3)) { on = want }
            settling = Date()
        } label: {
            BluetoothGlyph()
                // As tall as the digits of the level beside it (28 pt, about 20 pt high).
                .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .frame(width: 12, height: 20)
                // Grows under the pointer like the player's buttons beside it (on top of the icons' white).
                .scaleEffect(hovering ? 1.12 : 1)
                .animation(.smooth(duration: 0.3), value: hovering)
                .frame(width: 22, height: NowPlayingTile.topRow, alignment: .trailing)
                // A generous target around the small glyph, without moving it or the card's layout.
                .padding(.horizontal, 12).padding(.vertical, 10)
                .contentShape(Rectangle())
                .padding(.horizontal, -12).padding(.vertical, -10)
        }
        .buttonStyle(IconButton(active: on))
        .onHover { hovering = $0 }
        // The Devices card's + turns Bluetooth on to look: light up with it rather than a second later.
        .onChange(of: model.bluetoothScanning) { _, scanning in
            if scanning && !on {
                withAnimation(.smooth(duration: 0.3)) { on = true }
                settling = Date()
            }
        }
        .accessibilityLabel("Bluetooth")
        .accessibilityValue(on ? L("On") : L("Off"))
        // Follows it being switched elsewhere too (Control Centre, Settings).
        .task {
            guard !model.isSnapshot else { return }
            while !Task.isCancelled {
                let now = BluetoothPower.isOn
                if let settling, Date().timeIntervalSince(settling) < 4, now != on {
                    // Still on its way: keep showing what was asked for.
                } else {
                    settling = nil
                    if now != on { withAnimation(.smooth(duration: 0.3)) { on = now } }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// The Bluetooth rune, which SF Symbols doesn't have: a stem with two arrowheads to the right and the
/// crossing strokes to the left.
struct BluetoothGlyph: Shape {
    func path(in r: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var path = Path()
        path.move(to: p(0, 0.27))
        path.addLine(to: p(1, 0.73))
        path.addLine(to: p(0.5, 1))
        path.addLine(to: p(0.5, 0))
        path.addLine(to: p(1, 0.27))
        path.addLine(to: p(0, 0.73))
        return path
    }
}

/// Compact player tile: artwork and controls, title, artist, progress.
struct NowPlayingTile: View {
    @Environment(AppModel.self) private var model
    static let topRow: CGFloat = 36

    /// Always shown, so the panel keeps its layout when Spotify or Music closes; empty state when idle.
    var body: some View {
        let np = model.nowPlaying
        let track = np.track
        Card {
            HStack(alignment: .center, spacing: 0) {
                artwork(track == nil ? nil : np.artwork, idle: track == nil)
                    .modifier(PlayerLink(enabled: true) { if track == nil { openMusicApp() } else { np.open(.album) } })
                // Centred between the cover and the card's wall (the card's 12 pt padding included),
                // and between the card's top and the title, which is the cover's centre line.
                controls(np, playing: track?.isPlaying ?? false)
                    .disabled(track == nil)
                    .opacity(track == nil ? 0.3 : 1)
                    .frame(maxWidth: .infinity)
                    .offset(x: 6, y: -1)
            }
            .frame(height: Self.topRow)   // same as the device tile, so the titles line up
            VStack(alignment: .leading, spacing: 1) {
                if let track {
                    Text(track.title)
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        .modifier(PlayerLink(enabled: true, isText: true) { np.open(.song) })
                    Text(track.artist)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .modifier(PlayerLink(enabled: true, isText: true) { np.open(.artist) })
                } else {
                    // Nothing playing: the way to the picked app (Settings → Music app), and just a note under it.
                    Text(L("Open %@", MusicApp.name(model.musicApp)))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        .modifier(PlayerLink(enabled: true, isText: true) { openMusicApp() })
                    Text(L("Not playing")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let track {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let progress = track.duration > 0 ? track.position(at: context.date) / track.duration : 0
                    ThinSlider(value: progress, onEnd: { np.seek(to: $0 * track.duration) })
                }
                .frame(height: DeviceTile.bottomRow)
            } else {
                ThinSlider(value: 0).disabled(true).opacity(0.5)
                    .frame(height: DeviceTile.bottomRow)
            }
        }
        // Anywhere else on the card: to Spotify or Music while something plays.
        .contentShape(Rectangle())
        .onTapGesture { if track != nil { np.openPlayer() } }
    }

    private func openMusicApp() {
        guard !model.isSnapshot else { return }
        MusicApp.open(model.musicApp)
    }

    private func artwork(_ image: NSImage?, idle: Bool) -> some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                if idle, let icon = MusicApp.monoIcon(model.musicApp) {
                    // Nothing playing: the logo of the app a click opens, in white, like the note.
                    ZStack {
                        Rectangle().fill(Color.secondary.opacity(0.18))
                        Image(nsImage: icon).resizable().frame(width: 20, height: 20)
                            .foregroundStyle(Color.primary.opacity(0.85))
                    }
                } else {
                ZStack {
                    // Grey while the cover loads (or there's none), a touch brighter than when nothing plays.
                    Rectangle().fill(Color.secondary.opacity(idle ? 0.18 : 0.26))
                    Image(systemName: "music.note").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(idle ? Color.secondary : Color.primary.opacity(0.7))
                }
                }
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    @ViewBuilder
    private func controls(_ np: NowPlaying, playing: Bool) -> some View {
        let glyphs = HStack(spacing: 7) {
            Image(systemName: "backward.fill")
            Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 25)).frame(width: 24)
            Image(systemName: "forward.fill")
        }
        .font(.system(size: 17))
        if model.isSnapshot {
            glyphs   // ImageRenderer can't draw AppKit-backed buttons
        } else {
            HStack(spacing: 7) {
                Button(action: np.previous) { Image(systemName: "backward.fill") }
                Button(action: np.togglePlayPause) {
                    Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 25)).frame(width: 24)
                }
                Button(action: np.next) { Image(systemName: "forward.fill") }
            }
            .buttonStyle(PlayerControlStyle())
            .font(.system(size: 17))
            .foregroundStyle(.primary)
        }
    }
}

/// Previous, play/pause and next: a touch bigger under the pointer, like the cover, and smaller while pressed.
private struct PlayerControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration)
    }

    private struct Label: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed ? 0.92 : hovering ? 1.12 : 1)
                .animation(.smooth(duration: 0.3), value: hovering)
                .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

/// Apple's speaker: all three waves are always there and light up with the volume (so the icon never
/// changes width), and muting draws a slash through it.
struct VolumeIcon: View {
    let volume: VolumeInfo
    var size: CGFloat = 13
    var style: HierarchicalShapeStyle = .secondary

    static func isOff(_ v: VolumeInfo) -> Bool { v.muted || v.scalar < 0.005 }

    var body: some View {
        let off = Self.isOff(volume)
        let image = Image(systemName: off ? "speaker.slash.fill" : "speaker.wave.3.fill",
                          variableValue: off ? nil : volume.scalar)
        Group {
            if #available(macOS 15, *) {
                image.contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
            } else {
                image.contentTransition(.symbolEffect(.replace))
            }
        }
        .font(.system(size: size))
        .foregroundStyle(style)
        // One box for both glyphs: the slashed speaker is narrower but taller, and mustn't move the
        // slider or make the row (and the tile) taller.
        .frame(width: size * 1.7, height: (size * 1.3).rounded(.up), alignment: .leading)
        .animation(.smooth(duration: 0.25), value: off)
        .animation(.smooth(duration: 0.15), value: volume.scalar)
    }
}

/// Something on the top cards a click does something with (opens the song, its album, its artist;
/// opens the device's page): a hand cursor, and on hover a touch bigger, like the controls.
private struct PlayerLink: ViewModifier {
    let enabled: Bool
    var isText = false
    let action: () -> Void
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            // Text grows from its leading edge, so it stays lined up with the rest of the card.
            .scaleEffect(hovering && enabled ? (isText ? 1.06 : 1.04) : 1, anchor: isText ? .leading : .center)
            .animation(.smooth(duration: 0.3), value: hovering)
            .contentShape(Rectangle())
            .onHover { inside in
                guard enabled else { return }
                hovering = inside
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
            .onTapGesture { if enabled { action() } }
            // Gone while under the pointer (the name turning into its rename field): give the cursor back.
            .onDisappear { if hovering { hovering = false; NSCursor.pop() } }
    }
}
