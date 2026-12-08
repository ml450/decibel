import AppKit
import ApplicationServices

/// The open shortcut (Control twice unless changed: any one or two keys, pressed or tapped a few times)
/// toggles the panel from anywhere. Listening to keys in other apps needs Accessibility access, like
/// VolumeKeys. A shortcut with an ordinary key in it is kept from the app in front (⌥A shouldn't also type
/// an å); modifier taps are only listened to.
@MainActor
final class DoubleControl {
    var onDoubleTap: (() -> Void)?
    var combo: KeyCombo = .controlTwice { didSet { state = ComboDetector(combo: combo) } }
    /// Settings is recording a shortcut: keys pass straight through.
    var paused = false

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    var isRunning: Bool { tap != nil }

    /// A tap is a short press; taps this close together count as one go.
    nonisolated static let maxHold: TimeInterval = 0.3
    nonisolated static let maxGap: TimeInterval = 0.4

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        guard VolumeKeys.hasAccess else { return false }
        let types: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<DoubleControl>.fromOpaque(context).takeUnretainedValue()
            let keep = MainActor.assumeIsolated { me.handle(type, event) }
            return keep ? Unmanaged.passUnretained(event) : nil
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        log.info("Open shortcut: listening")
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        state = ComboDetector(combo: combo)
    }

    private var state = ComboDetector(combo: .controlTwice)
    /// An ordinary key that finished the shortcut: its repeats and release are kept back too.
    private var swallowing: UInt16?

    /// False to keep the event from everyone else.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        guard !paused else { return true }
        switch type {
        case .flagsChanged, .keyDown, .keyUp:
            let code = KeyCombo.normalized(UInt16(event.getIntegerValueField(.keyboardEventKeycode)))
            if let held = swallowing, held == code, type != .flagsChanged {
                if type == .keyUp { swallowing = nil }
                return false
            }
            let flag = KeyCombo.modifierFlag(code)
            let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            let fired = state.feed(code: code, isModifier: flag != nil, flagSet: flag.map { flags.contains($0) } ?? false,
                                   keyDown: type == .keyDown, at: ProcessInfo.processInfo.systemUptime)
            guard fired else { return true }
            onDoubleTap?()
            if type == .keyDown && flag == nil {
                swallowing = code
                return false
            }
            return true
        default:
            state.interrupt()
            return true
        }
    }
}
