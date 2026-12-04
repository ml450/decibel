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

/// A small volume bubble under the menu bar, for keys that macOS's own one can't show.
@MainActor
final class VolumeHUD {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private let state = HUDState()

    func show(_ volume: VolumeInfo) {
        state.volume = volume
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: frame.maxX - size.width - 12, y: frame.maxY - size.height - 8))
        }
        if !panel.isVisible || panel.alphaValue < 1 {
            panel.alphaValue = panel.isVisible ? panel.alphaValue : 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
        }
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let panel = self?.panel else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 },
                                                 completionHandler: { if panel.alphaValue == 0 { panel.orderOut(nil) } })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 236, height: 46),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: HUDView(state: state))
        return panel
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
        HStack(spacing: 10) {
            Image(systemName: VolumeButton.symbol(v))
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20)
                .contentTransition(.symbolEffect(.replace))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.15))
                    Capsule().fill(.primary)
                        .frame(width: geo.size.width * (v.muted ? 0 : v.scalar))
                }
            }
            .frame(height: 5)
            Text(v.muted ? "Off" : v.decibels.map { $0 > -0.5 ? "0 dB" : "−\(Int((-$0).rounded())) dB" } ?? "Off")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(width: 236, height: 46)
        .background(.regularMaterial, in: Capsule())
        .animation(.smooth(duration: 0.15), value: v)
    }
}
