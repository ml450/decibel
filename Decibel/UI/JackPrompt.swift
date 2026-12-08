import AppKit
import SwiftUI

/// "What's plugged in?" A glass bubble under the menu bar when something goes into the headphone jack,
/// which macOS can't tell apart (it's all "External Headphones"): the last two things used there as two
/// big buttons, and New. Gone after a while on its own, keeping the last one.
@MainActor
final class JackPrompt {
    private static let width: CGFloat = 340
    private static let lift: CGFloat = 10
    private static let stay: TimeInterval = 12

    private unowned let model: AppModel
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private let state = JackPromptState()

    init(model: AppModel) { self.model = model }

    func show(base: String) {
        state.base = base
        let content = JackPromptView(model: model, state: state) { [weak self] in self?.hide() }
        let host = NSHostingView(rootView: content.environment(model))
        let size = NSSize(width: Self.width, height: host.fittingSize.height)
        let panel = makePanel(size: size, content: host)
        self.panel?.orderOut(nil)
        self.panel = panel
        let home = homeFrame(size)
        panel.alphaValue = 0
        panel.setFrame(home.offsetBy(dx: 0, dy: motion), display: false)
        panel.orderFrontRegardless()
        animate(panel, to: home, alpha: 1, duration: 0.32, curve: CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1))
        scheduleHide()
    }

    /// Waits again while the pointer is on it, so it never leaves mid-choice.
    fileprivate func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.state.hovering { self.scheduleHide() } else { self.hide() }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stay, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        guard let panel else { return }
        self.panel = nil
        animate(panel, to: panel.frame.offsetBy(dx: 0, dy: motion / 2), alpha: 0, duration: 0.25,
                curve: CAMediaTimingFunction(name: .easeIn)) { panel.orderOut(nil) }
    }

    private var motion: CGFloat { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : Self.lift }

    private func animate(_ panel: NSPanel, to frame: NSRect, alpha: CGFloat, duration: Double,
                         curve: CAMediaTimingFunction, done: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = curve
            panel.animator().alphaValue = alpha
            panel.animator().setFrame(frame, display: true)
        }, completionHandler: done)
    }

    /// Top right, just under the menu bar, where the volume bubble shows too.
    private func homeFrame(_ size: NSSize) -> NSRect {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return NSRect(origin: .zero, size: size) }
        let f = screen.visibleFrame
        return NSRect(x: f.maxX - size.width - 12, y: f.maxY - size.height - 8, width: size.width, height: size.height)
    }

    private func makePanel(size: NSSize, content: NSView) -> NSPanel {
        let rect = NSRect(origin: .zero, size: size)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        content.frame = rect
        content.autoresizingMask = [.width, .height]
        let radius: CGFloat = 24
        if #available(macOS 26, *) {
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
            blur.wantsLayer = true
            blur.layer?.cornerRadius = radius
            blur.layer?.masksToBounds = true
            blur.addSubview(content)
            panel.contentView = blur
            panel.hasShadow = true
        }
        return panel
    }

    // MARK: Checks

    /// The bubble on a stand-in for the glass, for `--snapshot out.png --page jack`.
    static func snapshot(model: AppModel, dark: Bool) -> some View {
        let state = JackPromptState()
        state.base = model.jackOutputs.first.map(AppModel.jackBase) ?? ""
        return JackPromptView(model: model, state: state) {}
            .frame(width: width)
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(dark ? Color(white: 0.21) : Color(white: 0.94)))
            .padding(20)
            .background(dark ? Color(white: 0.08) : Color(white: 0.75))
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(model)
    }
}

@Observable @MainActor
final class JackPromptState {
    var base = ""
    var hovering = false
}

private struct JackPromptView: View {
    let model: AppModel
    let state: JackPromptState
    let close: () -> Void

    var body: some View {
        let options = Array(model.jackOutputs(base: state.base).prefix(2))
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "cable.connector").foregroundStyle(.secondary)
                Text("What did you plug in?")
            }
            .font(.system(size: 13, weight: .semibold))
            HStack(spacing: 8) {
                ForEach(options, id: \.uid) { p in
                    Choice(profile: p, current: p.uid == model.currentJack(base: state.base)) {
                        model.chooseJack(p.uid)
                        close()
                    }
                }
                if options.count < 2 {
                    Choice(profile: nil, current: false) {
                        close()
                        model.newJackOutput(base: state.base)
                    }
                }
            }
            if options.count >= 2 {
                Button("Something else") {
                    close()
                    model.newJackOutput(base: state.base)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, options.count >= 2 ? 12 : 14)
        .onHover { state.hovering = $0 }
    }
}

/// One answer: a big pill with the device's picture and name. The one picked last time is filled.
private struct Choice: View {
    let profile: DeviceProfile?
    let current: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: profile?.symbol ?? "plus")
                    .font(.system(size: 18, weight: .medium))
                    .frame(height: 22)
                Text(profile?.displayName ?? L("Something else"))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(current ? AnyShapeStyle(Theme.onAccent) : AnyShapeStyle(.primary))
            .frame(maxWidth: .infinity, minHeight: 72)
            .padding(.horizontal, 8)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(current ? AnyShapeStyle(Theme.accent)
                                  : AnyShapeStyle(Color.primary.opacity(scheme == .dark ? (hovering ? 0.2 : 0.13)
                                                                                         : (hovering ? 0.12 : 0.07))))
                    .brightness(current && hovering ? 0.06 : 0)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.3), value: hovering)
    }
}
