import AppKit
import SwiftUI

/// Live level as a big number ("56 dB"), coloured green / yellow / red by level; grey "Silent" when quiet.
/// Takes the place of the device icon in both the tile and the wide header.
struct LiveLevel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let spl = model.liveSPL {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(Format.db(spl))
                        .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(Theme.levelColor(spl))
                        .contentTransition(.numericText())
                    Text("dB").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                }
                .animation(.snappy, value: Int(spl))
            } else {
                Text(model.volume.isSilent && model.liveDBFS != nil ? "Muted" : "Silent")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(height: NowPlayingTile.topRow, alignment: .leading)   // same height as the album cover next to it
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
            OutputPicker()
            Spacer(minLength: 0)
            if model.volume.hasControl {
                HStack(spacing: 4) {
                    VolumeButton()
                    ThinSlider(value: model.volume.muted ? 0 : model.volume.scalar,
                               onChange: { model.setVolume($0) })
                    Text(model.volume.muted ? "Off" : "\(Int((model.volume.scalar * 100).rounded()))%")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }
                .frame(height: Self.bottomRow)   // same row as the player's progress, so the bars line up
            }
        }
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
                Text(track?.title ?? "Not playing")
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(track == nil ? .secondary : .primary)
                Text(track?.artist ?? "Spotify or Music")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
    }

    private func artwork(_ image: NSImage?, idle: Bool) -> some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Rectangle().fill(idle ? AnyShapeStyle(Color.secondary.opacity(0.18)) : AnyShapeStyle(Theme.accent.gradient))
                    Image(systemName: "music.note").font(.system(size: 14, weight: .medium))
                        .foregroundStyle(idle ? Color.secondary : Color.white)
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
            .buttonStyle(.borderless)
            .font(.system(size: 17))
            .foregroundStyle(.primary)
        }
    }
}

/// The speaker as macOS draws it; click to mute or unmute. It brightens under the pointer.
struct VolumeButton: View {
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        let v = model.volume
        if model.isSnapshot {
            VolumeIcon(volume: v)   // ImageRenderer can't draw AppKit-backed buttons
        } else {
            Button { model.toggleMute() } label: {
                VolumeIcon(volume: v, style: hovering ? .primary : .secondary)
            }
            .buttonStyle(.borderless)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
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

/// The device's name and kind, and a click away from the other outputs, like the Sound menu: pick one
/// and everything plays through it. The little arrows say it's a menu, the same as the pill menus.
private struct OutputPicker: View {
    @Environment(AppModel.self) private var model
    @State private var frame: CGRect = .zero
    @State private var hovering = false

    var body: some View {
        Button { show() } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(model.currentProfile?.displayName ?? model.device?.name ?? "No output device")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(hovering ? .primary : .secondary)
                }
                Text(model.currentProfile?.kind.label ?? " ")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.easeInOut(duration: 0.15)) { hovering = inside } }
        .background(GeometryReader { g in
            Color.clear.onAppear { frame = g.frame(in: .named(PanelRoot.space)) }
                .onChange(of: g.frame(in: .named(PanelRoot.space))) { _, f in frame = f }
        })
        .accessibilityLabel("Output: \(model.currentProfile?.displayName ?? model.device?.name ?? "none")")
    }

    private func show() {
        let menu = NSMenu()
        let header = NSMenuItem(title: "Output", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for device in OutputDeviceMonitor.selectableOutputs() {
            let profile = model.profiles[device.uid]
            let item = ClosureMenuItem(profile?.displayName ?? device.name) {
                OutputDeviceMonitor.setDefaultOutput(device.id)
            }
            item.image = NSImage(systemSymbolName: profile?.symbol ?? "speaker.wave.2",
                                 accessibilityDescription: nil)
            item.state = device.uid == model.device?.uid ? .on : .off
            menu.addItem(item)
        }
        PanelMenu.popUp(menu, below: frame)
    }
}
