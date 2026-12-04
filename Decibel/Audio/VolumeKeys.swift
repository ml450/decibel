import AppKit
import ApplicationServices
import SwiftUI

/// Catches the keyboard's volume keys so they can drive outputs macOS can't change (the GameHub).
/// Keys the handler doesn't take go on to macOS as usual. An event tap that can swallow keys needs
/// Accessibility access.
@MainActor
final class VolumeKeys {
    enum Key: Equatable { case up, down, mute }

    /// Return true to take the key (macOS then never sees it).
    var handler: ((_ key: Key, _ fine: Bool) -> Bool)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    var isRunning: Bool { tap != nil }

    static var hasAccess: Bool { AXIsProcessTrusted() }

    /// Shows macOS's "allow Decibel to control this computer" prompt.
    static func askForAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// False until Accessibility is allowed.
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        guard Self.hasAccess else { return false }
        let mask = CGEventMask(1 << Self.systemDefined)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let keys = Unmanaged<VolumeKeys>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated { keys.handle(type, event) }
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        log.info("Volume keys: listening")
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
    }

    // NX_SYSDEFINED events with subtype 8 (NX_SUBTYPE_AUX_CONTROL_BUTTONS) carry the media keys.
    nonisolated static let systemDefined: UInt32 = 14

    struct Press: Equatable {
        let key: Key
        let down: Bool
    }

    /// data1 = key code << 16 | state << 8 | repeat; state 0x0A is down, 0x0B up.
    /// Key codes: 0 NX_KEYTYPE_SOUND_UP, 1 NX_KEYTYPE_SOUND_DOWN, 7 NX_KEYTYPE_MUTE.
    nonisolated static func decode(subtype: Int16, data1: Int) -> Press? {
        guard subtype == 8 else { return nil }
        let code = (data1 & 0xFFFF_0000) >> 16
        let state = (data1 & 0xFF00) >> 8
        let key: Key
        switch code {
        case 0: key = .up
        case 1: key = .down
        case 7: key = .mute
        default: return nil
        }
        return Press(key: key, down: state == 0x0A)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == Self.systemDefined, let ns = NSEvent(cgEvent: event),
              let press = Self.decode(subtype: ns.subtype.rawValue, data1: ns.data1) else {
            return Unmanaged.passUnretained(event)
        }
        // Option+Shift: fine steps, as macOS does.
        let fine = ns.modifierFlags.contains(.option) && ns.modifierFlags.contains(.shift)
        // Ask on key down (and repeats); take the key up with it, so macOS sees neither half.
        if press.down {
            lastTaken = handler?(press.key, fine) ?? false
        }
        return lastTaken ? nil : Unmanaged.passUnretained(event)
    }

    private var lastTaken = false
}

/// A volume bubble under the menu bar, drawn like macOS's own (a glass pill, the speaker and sixteen
/// segments), for outputs whose keys macOS's bubble can't show.
@MainActor
final class VolumeHUD {
    static let size = NSSize(width: 300, height: 64)
    /// How far above its place it starts, so it drops in from the menu bar.
    private static let lift: CGFloat = 10

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var shown = false
    private let state = HUDState()

    func show(_ volume: VolumeInfo) {
        state.volume = volume
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let home = homeFrame()
        if !shown {
            shown = true
            if !panel.isVisible {
                panel.alphaValue = 0
                panel.setFrame(home.offsetBy(dx: 0, dy: Self.motion), display: false)
                panel.orderFrontRegardless()
            }
            // Fast out, gentle landing (or back from wherever a fade-out had got to).
            animate(panel, to: home, alpha: 1, duration: 0.32, curve: CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1))
        }
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func hide() {
        guard let panel, shown else { return }
        shown = false
        animate(panel, to: homeFrame().offsetBy(dx: 0, dy: Self.motion / 2), alpha: 0, duration: 0.3,
                curve: CAMediaTimingFunction(name: .easeIn)) { [weak self] in
            if self?.shown == false { panel.orderOut(nil) }
        }
    }

    private static var motion: CGFloat {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : lift
    }

    private func animate(_ panel: NSPanel, to frame: NSRect, alpha: CGFloat, duration: Double,
                         curve: CAMediaTimingFunction, done: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = curve
            panel.animator().alphaValue = alpha
            panel.animator().setFrame(frame, display: true)
        }, completionHandler: done)
    }

    /// Top right, just under the menu bar.
    private func homeFrame() -> NSRect {
        let size = Self.size
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return NSRect(origin: .zero, size: size) }
        let f = screen.visibleFrame
        return NSRect(x: f.maxX - size.width - 12, y: f.maxY - size.height - 8, width: size.width, height: size.height)
    }

    private func makePanel() -> NSPanel {
        let rect = NSRect(origin: .zero, size: Self.size)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let content = NSHostingView(rootView: HUDView(state: state))
        content.frame = rect
        content.autoresizingMask = [.width, .height]
        let radius = rect.height / 2
        if #available(macOS 26, *) {
            // Liquid Glass, like macOS's own bubble: it bends and blurs what's behind it.
            let glass = NSGlassEffectView(frame: rect)
            glass.cornerRadius = radius
            glass.contentView = content
            panel.contentView = glass
            panel.hasShadow = false
        } else {
            let blur = NSVisualEffectView(frame: rect)
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.maskImage = Self.capsuleMask(radius: radius)
            blur.addSubview(content)
            panel.contentView = blur
            panel.hasShadow = true
        }
        return panel
    }

    private static func capsuleMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    // MARK: Checks

    /// The bubble at a few levels on a stand-in for the glass (ImageRenderer can't draw it), for
    /// `--snapshot out.png --page hud`.
    static func snapshot(dark: Bool) -> some View {
        // Full, two key steps, a fine step in between (part lit), and off.
        let levels: [VolumeInfo] = [Self.demoVolume(attenuation: 0), Self.demoVolume(attenuation: 28),
                                    Self.demoVolume(attenuation: 30), Self.demoVolume(attenuation: 46),
                                    Self.demoVolume(attenuation: 20, muted: true)]
        return VStack(spacing: 14) {
            ForEach(levels.indices, id: \.self) { i in
                let state = HUDState()
                let _ = state.volume = levels[i]
                HUDView(state: state)
                    .background(Capsule().fill(dark ? Color(white: 0.21) : Color(white: 0.94)))
            }
        }
        .padding(20)
        .background(dark ? Color(white: 0.08) : Color(white: 0.75))
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    private static var demoHUD: VolumeHUD?

    /// `--hud-demo`: the bubble going down, off and up again, as the GameHub's keys drive it, then quits.
    static func runDemo() {
        let hud = VolumeHUD()
        demoHUD = hud
        var steps: [(Double, VolumeInfo)] = []
        var t = 0.5
        for a in GameHub.steps where a >= 21 { steps.append((t, demoVolume(attenuation: a))); t += 0.18 }
        steps.append((t, demoVolume(attenuation: 56, muted: true)))
        t += 2.6   // long enough to fade out and drop in again
        for a in GameHub.steps.reversed() where a >= 7 { steps.append((t, demoVolume(attenuation: a))); t += 0.18 }
        for a in [8, 9, 10] { steps.append((t, demoVolume(attenuation: a))); t += 0.3 }   // fine steps
        for (time, volume) in steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + time) { hud.show(volume) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + t + 2.4) { exit(0) }
    }

    private static func demoVolume(attenuation: Int, muted: Bool = false) -> VolumeInfo {
        let max = Double(GameHub.maxAttenuation)
        return VolumeInfo(scalar: 1 - Double(attenuation) / max, decibels: -Double(attenuation), muted: muted,
                          hasControl: true, source: .hardware)
    }
}

@Observable @MainActor
private final class HUDState {
    var volume = VolumeInfo.unity
}

private struct HUDView: View {
    let state: HUDState

    var body: some View {
        let v = state.volume
        HStack(spacing: 8) {
            VolumeIcon(volume: v, size: 22, style: .primary)
            SegmentBar(level: Self.level(v))
                .frame(height: 3)
                .animation(.smooth(duration: 0.25), value: Self.level(v))
        }
        .padding(.leading, 20)
        .padding(.trailing, 26)
        .frame(width: VolumeHUD.size.width, height: VolumeHUD.size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Volume")
        .accessibilityValue(VolumeIcon.isOff(v) ? "Off" : "\(Int((v.scalar * 100).rounded())) %")
    }

    /// The GameHub's steps land on whole dB, up to half a dB off a sixteenth: those show as whole segments.
    static func level(_ v: VolumeInfo) -> Double {
        guard !VolumeIcon.isOff(v) else { return 0 }
        let segments = v.scalar * Double(SegmentBar.segments)
        return (abs(segments - segments.rounded()) < 0.15 ? segments.rounded() : segments) / Double(SegmentBar.segments)
    }
}

/// macOS's volume bar: sixteen short segments that fill with white from the left. The white edge slides
/// through each segment (animatable), so a change runs along the bar instead of segments flipping; between
/// steps (fine steps, the box's wheel) the segment at the edge is part filled.
private struct SegmentBar: View, Animatable {
    var level: Double
    static let segments = 16
    static let gap: CGFloat = 2

    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        Canvas { ctx, size in
            let n = CGFloat(Self.segments)
            let width = (size.width - Self.gap * (n - 1)) / n
            let lit = CGFloat(min(1, max(0, level))) * n
            for i in 0..<Self.segments {
                let rect = CGRect(x: CGFloat(i) * (width + Self.gap), y: 0, width: width, height: size.height)
                let segment = Path(roundedRect: rect, cornerRadius: size.height / 2)
                ctx.fill(segment, with: .color(.primary.opacity(0.22)))
                let part = min(1, max(0, lit - CGFloat(i)))
                guard part > 0 else { continue }
                var filled = ctx
                filled.clip(to: Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width * part, height: rect.height)))
                filled.fill(segment, with: .color(.primary))
            }
        }
    }
}
