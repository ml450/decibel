import AppKit
import QuartzCore

/// Menu bar item: just the ear while it's quiet; the level fades and slides out to the left of it when
/// sound plays. Status items grow to the left, so keeping the ear on the right means it never moves.
/// The ear and number are our own subviews so the width and text can be animated.
@MainActor
final class StatusItemController {
    let item: NSStatusItem
    /// Called whenever the item's width changes, so an open panel can stay anchored to the ear.
    var onResize: (() -> Void)?

    /// The ear, in the button's coordinates. It never moves on screen (the item grows to the left),
    /// so anchoring the panel here keeps it still while the number comes and goes.
    var earRect: NSRect {
        guard let button = item.button else { return .zero }
        return NSRect(x: icon.frame.minX, y: 0, width: iconWidth, height: button.bounds.height)
    }

    private let icon = PassthroughImageView()
    private let label = PassthroughLabel(labelWithString: "")
    /// While Loudness measures: the integrated value ("−12.7"), left of the level.
    private let lufsLabel = PassthroughLabel(labelWithString: "")
    private var lufsShown = false
    private var frameObserver: NSObjectProtocol?
    private let lufsGap: CGFloat = 5
    /// A beta has a small β after the ear, so it's plain which one is running.
    private static let isBeta = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "").contains("beta")
    private let iconWidth: CGFloat = isBeta ? 36 : 28
    private let slide: CGFloat = 8
    private var visible = false
    private var keepBox = false

    init() {
        item = NSStatusBar.system.statusItem(withLength: iconWidth)
        guard let button = item.button else { return }
        button.setAccessibilityLabel("Decibel")

        let image = NSImage(systemSymbolName: "ear", accessibilityDescription: "Decibel")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        icon.image = Self.isBeta ? image.map(Self.withBeta) : image
        icon.image?.isTemplate = true
        icon.imageScaling = .scaleNone
        icon.frame = NSRect(x: button.bounds.width - iconWidth, y: 0, width: iconWidth, height: button.bounds.height)
        icon.autoresizingMask = [.height]   // placed by hand: at the right edge, held still on screen while resizing
        button.addSubview(icon)

        label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.alphaValue = 0
        label.alignment = .right                            // the number always hugs the ear
        label.autoresizingMask = []   // laid out against the ear by hand
        button.addSubview(label)

        // The button takes a new width a moment after the item does: re-anchor the panel (and the
        // numbers) once it has, so the arrow points at the ear.
        button.postsFrameChangedNotifications = true
        frameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                               object: button, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.watchWindow()
                self.placeEar()
                self.onResize?()
            }
        }

        lufsLabel.alphaValue = 0
        lufsLabel.alignment = .right
        lufsLabel.lineBreakMode = .byClipping
        lufsLabel.autoresizingMask = []
        button.addSubview(lufsLabel)
        // Learn where the ear rests from the start, so the first number to show up can hold it there.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.watchWindow() } }
    }

    /// The ear with a small β beside it, low like a subscript, in one template image.
    private static func withBeta(_ ear: NSImage) -> NSImage {
        let beta = NSAttributedString(string: "β", attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold),
                                                                 .foregroundColor: NSColor.black])
        let b = beta.size()
        let size = NSSize(width: ear.size.width + 1.5 + b.width, height: max(ear.size.height, b.height))
        return NSImage(size: size, flipped: false) { _ in
            ear.draw(in: NSRect(x: 0, y: (size.height - ear.size.height) / 2, width: ear.size.width, height: ear.size.height))
            beta.draw(at: NSPoint(x: ear.size.width + 1.5, y: -1))
            return true
        }
    }

    /// `text` nil = quiet (only the ear is shown).
    /// `keepBox`: a short silence while sound is on (between songs). The number fades, but the box keeps
    /// its width; it only shrinks to the ear when muted or nothing plays.
    func update(text: String?, color: NSColor, keepBox: Bool = false) {
        self.keepBox = keepBox
        guard let text else {
            if visible {
                reveal(false)
            } else if !keepBox, !holdWidth, tween == nil, abs(item.length - restLength) > 0.5 {
                animate(revealTo: 0, lengthTo: restLength, duration: 0.24, easeOut: false)
            }
            return
        }
        let widthChanged = max(2, text.count) != max(2, label.stringValue.count)
        label.stringValue = text
        label.textColor = color
        if tween == nil { layoutLabel(offset: slide * (1 - revealed)) }   // new text, new width: re-hug the ear
        if !visible {
            reveal(true)
        } else if widthChanged {
            // 9 → 10: glide to the new width instead of jumping.
            animate(revealTo: 1, lengthTo: holdWidth ? max(item.length, expandedLength) : expandedLength,
                    duration: 0.18, easeOut: true)
        }
    }

    /// Room for two digits at least, so 1 dB and 22 dB get the same box; only 100+ widens it.
    private var numberWidth: CGFloat {
        let two = ("88" as NSString).size(withAttributes: [.font: label.font as Any]).width
        return ceil(max(two, label.intrinsicContentSize.width))
    }

    /// Set while the level shows in the menu bar: the box then always keeps room for a two-digit level,
    /// so it never has to grow when sound starts. (A status item that grows is slid into place by the
    /// menu bar out of step with our drawing, which made the ear hop.) Quiet, the ear sits at its right end.
    var reserveLevel = false {
        didSet {
            guard reserveLevel != oldValue, !visible, !holdWidth, tween == nil else { return }
            item.length = snap(restLength)
            placeEar()
            onResize?()
        }
    }

    /// The width while quiet: just the ear, or the ear plus room for the level.
    private var restLength: CGFloat {
        guard reserveLevel else { return iconWidth }
        let two = ("88" as NSString).size(withAttributes: [.font: label.font as Any]).width
        return iconWidth + ceil(two) + 2
    }

    private var expandedLength: CGFloat { iconWidth + numberWidth + 2 + (lufsShown ? lufsWidth + 2 + lufsGap : 0) }

    /// Room for "−88.8" at least, so the box doesn't twitch as the value changes.
    private var lufsWidth: CGFloat {
        let widest = Self.lufsText("−88.8", color: .labelColor).size().width
        return ceil(max(widest, lufsLabel.intrinsicContentSize.width))
    }

    private static func lufsText(_ number: String, color: NSColor) -> NSAttributedString {
        let s = NSAttributedString(string: number, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
            .foregroundColor: color])
        return s
    }

    /// The integrated loudness while measuring, or nil. It fades in to the left of the level, the box
    /// widening with it, and back out when measuring stops.
    func setLoudness(_ number: String?, color: NSColor) {
        if let number { lufsLabel.attributedStringValue = Self.lufsText(number, color: color) }
        let show = number != nil && visible
        if tween == nil { layoutLabel(offset: slide * (1 - revealed)) }
        guard show != lufsShown else { return }
        lufsShown = show
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = show ? 0.3 : 0.2
            lufsLabel.animator().alphaValue = show ? 1 : 0
        }
        if visible || holdWidth {
            animate(revealTo: revealed, lengthTo: holdWidth ? max(item.length, expandedLength) : expandedLength,
                    duration: 0.3, easeOut: true)
        }
    }

    /// 0 = only the ear, 1 = number fully shown.
    private var revealed: CGFloat = 0

    private var scale: CGFloat { item.button?.window?.backingScaleFactor ?? 2 }
    /// Whole device pixels, so the ear and number never sit between pixels mid-animation (that shimmer
    /// read as stutter).
    private func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }

    // MARK: Keeping the ear still

    /// Where on screen the ear's right edge must stay while the menu bar catches up with a new width.
    /// A wider item first grows to the right and is only then moved left by the menu bar, so an ear simply
    /// pinned to the item's right edge would hop right and back.
    private var earAnchor: CGFloat?
    /// The ear's place on screen once the item's window has stood still for a moment. Unknown at launch,
    /// while the menu bar is still placing the item, so nothing is held then (holding a spot the item
    /// hadn't settled on yet is what made the ear hop right and back).
    private var restingEar: CGFloat?
    private var settle: DispatchWorkItem?
    private var windowObservers: [NSObjectProtocol] = []

    private func watchWindow() {
        guard windowObservers.isEmpty, let window = item.button?.window else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window,
                                                                          queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.placeEar()
                    self?.waitForStill()
                }
            })
        }
        waitForStill()
    }

    /// Once the window has stopped moving: let go of the ear and remember where it rests.
    private func waitForStill() {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.earAnchor = nil
                self.placeEar()
                self.restingEar = self.earOnScreen()
            }
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func earOnScreen() -> CGFloat? {
        guard let button = item.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(icon.frame, to: nil)).maxX
    }

    private func holdEar() {
        watchWindow()
        if earAnchor == nil { earAnchor = restingEar }
        waitForStill()
    }

    /// The ear at the item's right edge, or, while a resize settles, wherever keeps it still on screen.
    private func placeEar() {
        guard let button = item.button else { return }
        var x = button.bounds.width - iconWidth
        if let earAnchor, let window = button.window {
            let buttonOnScreen = window.convertToScreen(button.convert(button.bounds, to: nil))
            x = earAnchor - iconWidth - buttonOnScreen.minX
        }
        icon.frame = NSRect(x: snap(x), y: 0, width: iconWidth, height: button.bounds.height)
        if tween == nil { layoutLabel(offset: slide * (1 - revealed)) }
    }

    /// Right-aligned against the ear; `offset` > 0 tucks it towards (behind) the ear.
    private func layoutLabel(offset: CGFloat) {
        guard let button = item.button else { return }
        // Against the ear, wherever it is held.
        let earX = icon.frame.minX
        let size = label.intrinsicContentSize
        let labelWidth = ceil(size.width) + 2
        label.frame = NSRect(x: snap(earX + 2 - labelWidth + offset),
                             y: snap((button.bounds.height - size.height) / 2), width: labelWidth, height: size.height)
        // A fixed box as wide as "−88.8", right-aligned, so the last digit is never clipped as values change.
        let lufsSize = lufsLabel.intrinsicContentSize
        let lufsW = lufsWidth + 4
        lufsLabel.frame = NSRect(x: snap(earX + 2 - numberWidth - 2 - lufsGap - lufsW + offset),
                                 y: snap((button.bounds.height - lufsSize.height) / 2), width: lufsW, height: lufsSize.height)
    }

    /// One tween drives the item width, the number's slide and its fade together, so they stay in step.
    /// NSStatusItem.length isn't animatable, hence the manual tween.
    private func reveal(_ show: Bool) {
        visible = show
        if !show && lufsShown {
            lufsShown = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                lufsLabel.animator().alphaValue = 0
            }
        }
        // While the panel is open the item keeps its width: macOS re-centres status items when they
        // resize, which made the ear jump on mute/unmute. The number just fades in and out in place.
        animate(revealTo: show ? 1 : 0,
                lengthTo: show ? expandedLength : (holdWidth || keepBox ? item.length : restLength),
                duration: show ? 0.3 : 0.24, easeOut: show)
    }

    private var tween: (begin: CFTimeInterval, duration: Double, easeOut: Bool,
                        reveal: (CGFloat, CGFloat), length: (CGFloat, CGFloat))?
    private var displayLink: CADisplayLink?

    private func animate(revealTo: CGFloat, lengthTo: CGFloat, duration: Double, easeOut: Bool) {
        tween = (CACurrentMediaTime(), duration, easeOut, (revealed, revealTo), (item.length, lengthTo))
        if displayLink == nil, let button = item.button {
            // Ticks in step with the display's refresh, unlike a Timer, so frames are evenly spaced.
            let link = button.displayLink(target: self, selector: #selector(step))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        step()
    }

    @objc private func step() {
        guard let tw = tween else { return }
        let t = min(1, (CACurrentMediaTime() - tw.begin) / tw.duration)
        // Smooth ease (cubic) both ways; ease-out when appearing, ease-in-out when leaving.
        let eased = CGFloat(tw.easeOut ? 1 - pow(1 - t, 3) : (t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2))
        revealed = tw.reveal.0 + (tw.reveal.1 - tw.reveal.0) * eased
        // The width changes in one step, not frame by frame: each change makes the menu bar lay out all
        // its items again, which read as the box shoving sideways. Growing, it takes the new width at
        // once and the number glides into the room; shrinking, it keeps its width until the number is gone.
        let length = snap(tw.length.1 > tw.length.0 ? tw.length.1 : (t >= 1 ? tw.length.1 : tw.length.0))
        if abs(length - item.length) > 0.01 {
            holdEar()
            item.length = length
            onResize?()
        }
        label.alphaValue = revealed
        layoutLabel(offset: slide * (1 - revealed))
        if t >= 1 {
            tween = nil
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    /// Set while the panel is open; releasing it shrinks the item if the number is gone.
    var holdWidth = false {
        didSet {
            guard !holdWidth, !visible, !keepBox, abs(item.length - restLength) > 0.5 else { return }
            reveal(false)
        }
    }
}

/// Subviews must not swallow clicks meant for the status item button.
private final class PassthroughImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class PassthroughLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
