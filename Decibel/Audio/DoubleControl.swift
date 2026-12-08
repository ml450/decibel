import AppKit
import ApplicationServices

/// Pressing Control twice, on its own, toggles the panel from anywhere. The tap only listens (it never
/// takes a key), but listening to keys in other apps still needs Accessibility access, like VolumeKeys.
@MainActor
final class DoubleControl {
    var onDoubleTap: (() -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    var isRunning: Bool { tap != nil }

    /// A tap is a short press of Control alone; two of them this close together are a double tap.
    nonisolated static let maxHold: TimeInterval = 0.3
    nonisolated static let maxGap: TimeInterval = 0.4

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        guard VolumeKeys.hasAccess else { return false }
        let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                          eventsOfInterest: mask, callback: { _, type, event, context in
            if let context {
                let me = Unmanaged<DoubleControl>.fromOpaque(context).takeUnretainedValue()
                let flags = event.flags
                MainActor.assumeIsolated { me.handle(type, flags) }
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        log.info("Double Control: listening")
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        state = Detector()
    }

    private var state = Detector()

    private func handle(_ type: CGEventType, _ flags: CGEventFlags) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let event: Detector.Event = type == .flagsChanged ? .modifiers(Detector.Mods(flags)) : .other
        if state.feed(event, at: ProcessInfo.processInfo.systemUptime) { onDoubleTap?() }
    }

    /// The timing logic on its own, so the self-test can drive it.
    struct Detector {
        enum Mods: Equatable {
            case none, controlOnly, other
            init(_ flags: CGEventFlags) {
                let held = flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift, .maskSecondaryFn])
                self = held.isEmpty ? .none : held == .maskControl ? .controlOnly : .other
            }
        }
        enum Event { case modifiers(Mods), other }

        private var pressedAt: TimeInterval?   // Control went down alone and nothing else has happened since
        private var lastTap: TimeInterval?

        /// True on the release that completes a double tap.
        mutating func feed(_ event: Event, at t: TimeInterval) -> Bool {
            switch event {
            case .other, .modifiers(.other):
                // A key, a click (Control-click) or another modifier: not a tap.
                pressedAt = nil
                lastTap = nil
            case .modifiers(.controlOnly):
                pressedAt = t
            case .modifiers(.none):
                guard let down = pressedAt else { return false }
                pressedAt = nil
                guard t - down <= DoubleControl.maxHold else { lastTap = nil; return false }
                if let last = lastTap, t - last <= DoubleControl.maxGap {
                    lastTap = nil
                    return true
                }
                lastTap = t
            }
            return false
        }
    }
}
