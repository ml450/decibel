import AppKit
import SwiftUI

/// Top left in the Loudness card: opens the history. Placed like the ? on the other side.
struct HistoryButton: View {
    @Environment(AppModel.self) private var model
    @State private var hovered = false

    var body: some View {
        Button {
            model.backPage = .loudness
            model.page = .loudnessHistory
        } label: {
            Image(systemName: "clock.arrow.circlepath").font(.system(size: 15))
                .foregroundStyle(hovered ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .accessibilityLabel("History")
        .padding(.top, 9)
        .padding(.leading, 9)
    }
}

/// Past loudness measurements, newest first. Swipe one left (two fingers, or drag) to delete it and right
/// to hide it, as in Mail; right-click to rename, hide or delete it.
struct LoudnessHistoryPage: View {
    @Environment(AppModel.self) private var model
    /// The row swiped open; opening another closes it.
    @State private var openRow: Int64? = Self.snapshotSwipe != 0 ? -1 : nil
    /// The row whose name is being edited.
    @State private var renaming: Int64?
    @State private var showHidden = false
    @State private var toggleHovered = false
    /// Hidden rows fade in after the list has grown, and out before it shrinks, so it never bounces.
    @State private var hiddenFade = 1.0

    /// Room for seven rows (and half of the next, so it reads as scrollable); more scroll.
    private static let rowHeight: CGFloat = 52
    private static let visibleRows = 7
    /// Snapshots: `swiped` opens the first row to Delete, `swipedright` to Hide.
    fileprivate static let snapshotSwipe: CGFloat = {
        let args = CommandLine.arguments
        guard args.contains("--snapshot") else { return 0 }
        return args.contains("swipedright") ? 1 : args.contains("swiped") ? -1 : 0
    }()

    private func rows(_ entries: [LoudnessEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                if i > 0 { Divider() }
                HistoryRow(entry: e, openRow: $openRow, renaming: $renaming, showsHidden: showHidden,
                           snapshotOpen: openRow == -1 && i == 0 ? Self.snapshotSwipe : 0)
                    .frame(height: Self.rowHeight)
                    .opacity(e.hidden ? hiddenFade : 1)
            }
        }
    }

    var body: some View {
        let entries = model.loudnessHistory
        let shown = entries.filter { !$0.hidden || showHidden }
        let hiddenCount = entries.filter(\.hidden).count
        VStack(spacing: 0) {
            PageHeader(title: "History")
            Divider()
            VStack(spacing: 8) {
                if entries.isEmpty {
                    Card {
                        VStack(spacing: 6) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 28))
                                .foregroundStyle(.secondary)
                            Text("No measurements yet").font(.system(size: 15, weight: .semibold))
                            Text("Measurements you save show up here.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                } else {
                    Card {
                        // Only a long list scrolls; a short one is just its rows.
                        if shown.count > Self.visibleRows {
                            ScrollView { rows(shown) }
                                .frame(height: CGFloat(Self.visibleRows) * Self.rowHeight + Self.rowHeight / 2)
                        } else if !shown.isEmpty {
                            rows(shown)
                        }
                        if hiddenCount > 0 {
                            hiddenToggle(hiddenCount)
                                .frame(maxWidth: .infinity)
                                .padding(.top, shown.isEmpty ? 0 : 4)
                        }
                    }
                    Button("Clear History", role: .destructive) { confirmClear() }
                        .buttonStyle(.pill(.destructive, wide: true))
                }
            }
            .padding(12)
        }
        .animation(.smooth(duration: 0.25), value: entries)
        .onChange(of: hiddenCount) { _, n in if n == 0 { showHidden = false } }
    }

    /// "Show 2 hidden" / "Hide 2 hidden", as under the devices in Hearing.
    private func hiddenToggle(_ count: Int) -> some View {
        Button {
            var t = Transaction(); t.disablesAnimations = true
            if showHidden {
                withAnimation(.easeIn(duration: 0.15)) { hiddenFade = 0 } completion: {
                    withAnimation(.smooth(duration: 0.35)) { showHidden = false } completion: {
                        withTransaction(t) { hiddenFade = 1 }
                    }
                }
            } else {
                withTransaction(t) { hiddenFade = 0 }
                withAnimation(.smooth(duration: 0.35)) { showHidden = true }
                withAnimation(.easeOut(duration: 0.35).delay(0.12)) { hiddenFade = 1 }
            }
        } label: {
            Text("\(showHidden ? L("Hide") : L("Show")) \(count) hidden")
                .contentTransition(.identity)
                .foregroundStyle(Theme.accent)
                .opacity(toggleHovered ? 0.7 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { toggleHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: toggleHovered)
        .font(.system(size: 12, weight: .medium))
    }

    private func confirmClear() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Clear the history?")
        alert.informativeText = L("All saved loudness measurements are deleted. This can't be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Clear")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        withAnimation(.smooth(duration: 0.25)) { model.clearLoudnessHistory() }
    }
}

private struct HistoryRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    let entry: LoudnessEntry
    @Binding var openRow: Int64?
    @Binding var renaming: Int64?
    /// Hidden rows are on show, so hiding one leaves it in place.
    var showsHidden = false
    /// Snapshots: −1 opens it to Delete, 1 to Hide.
    var snapshotOpen: CGFloat = 0

    /// How far the row slides to show its button; past `fullSwipe` of the row's width it just goes.
    private static let reveal: CGFloat = 76
    private static let fullSwipe: CGFloat = 0.6

    @State private var offset: CGFloat = 0
    @State private var base: CGFloat = 0
    @State private var width: CGFloat = 300
    @State private var hovering = false
    @State private var swiping = false
    @State private var monitor: Any?
    @State private var rightClicks = RightClickWatcher()
    @State private var menuOpen = false
    @State private var draft = ""
    @FocusState private var nameFocused: Bool

    private var isRenaming: Bool { renaming == entry.id && entry.id != nil }

    var body: some View {
        ZStack {
            // Behind the row, as wide as it has slid: the red Delete on the right, the grey Hide on the left.
            if offset < 0 {
                action(L("Delete"), symbol: "trash.fill", color: .red, width: -offset) { delete() }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if offset > 0 {
                action(entry.hidden ? L("Unhide") : L("Hide"), symbol: entry.hidden ? "eye.fill" : "eye.slash.fill", color: Color(nsColor: .systemGray), width: offset) {
                    toggleHidden()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            content
                .background {
                    if menuOpen || (hovering && offset == 0 && !swiping && !isRenaming) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(scheme == .dark ? 0.14 : 0.09))
                            .padding(.horizontal, -6)
                            .padding(.vertical, 4)
                    }
                }
                .offset(x: offset)
        }
        .clipped()
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .gesture(drag, including: isRenaming ? .subviews : .all)
        .onTapGesture {
            if offset != 0 { close() } else if !isRenaming, let id = entry.id { model.page = .loudnessEntry(id) }
        }
        .onHover { inside in
            hovering = inside
            if inside {
                watchScroll()
                rightClicks.start { openMenu($0) }
            } else {
                if !swiping { unwatchScroll() }
                rightClicks.stop()
            }
        }
        .onChange(of: openRow) { _, row in if row != entry.id, offset != 0, !swiping { close() } }
        .onDisappear { unwatchScroll(); rightClicks.stop() }
        .onAppear { if snapshotOpen != 0 { offset = snapshotOpen * Self.reveal } }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: L("Rename")) { startRename() }
        .accessibilityAction(named: entry.hidden ? L("Unhide") : L("Hide")) { toggleHidden() }
        .accessibilityAction(named: L("Delete")) { delete() }
    }

    private func action(_ title: String, symbol: String, color: Color, width: CGFloat, perform: @escaping () -> Void) -> some View {
        SwipeAction(title: title, symbol: symbol, color: color, width: width,
                    armed: width > Self.reveal / 2, interactive: !swiping, perform: perform)
    }

    private var content: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if isRenaming {
                    TextField("", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .focused($nameFocused)
                        .onSubmit { commitRename() }
                        .onExitCommand { renaming = nil }
                        .onChange(of: nameFocused) { _, focused in if !focused { commitRename() } }
                } else {
                    Text(entry.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                Text(details).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(LoudnessTab.number(entry.integrated))
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(LoudnessTab.color(entry.integrated - entry.target))
                Text("LUFS").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .opacity(entry.hidden ? 0.45 : 1)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    // MARK: Right-click

    /// Rename, Hide (or Unhide) and, in red, Delete. The row keeps a soft highlight while the menu is open.
    private func openMenu(_ event: NSEvent) -> Bool {
        guard hovering, entry.id != nil else { return false }
        let items: [PopupMenu.Item] = [
            .init(L("Rename")) { startRename() },
            .init(entry.hidden ? L("Unhide") : L("Hide")) { toggleHidden() },
            .init(L("Delete"), destructive: true) { delete() },
        ]
        menuOpen = true
        DispatchQueue.main.async {
            PopupMenu.show(items, for: event)
            menuOpen = false
        }
        return true
    }

    private func startRename() {
        close()
        draft = entry.title
        renaming = entry.id
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { nameFocused = true }
    }

    private func commitRename() {
        guard isRenaming else { return }
        model.renameLoudnessEntry(entry, to: draft)
        renaming = nil
    }

    // MARK: Swiping

    /// Click and drag sideways.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { g in
                guard abs(g.translation.width) > abs(g.translation.height) || swiping else { return }
                if !swiping { begin() }
                move(to: base + g.translation.width)
            }
            .onEnded { _ in if swiping { settle() } }
    }

    /// Two fingers on the trackpad (what Mail answers to). Only sideways scrolls are taken; up and down
    /// still scroll the list.
    private func watchScroll() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let take = MainActor.assumeIsolated { () -> Bool in
                handleScroll(phase: event.phase, momentum: event.momentumPhase,
                             dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                             inverted: event.isDirectionInvertedFromDevice)
            }
            return take ? nil : event
        }
    }

    private func unwatchScroll() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handleScroll(phase: NSEvent.Phase, momentum: NSEvent.Phase, dx: CGFloat, dy: CGFloat, inverted: Bool) -> Bool {
        if !momentum.isEmpty { return swiping || offset != 0 }   // the glide after lifting: ours to swallow
        if phase.contains(.began) {
            guard hovering, !isRenaming, abs(dx) > abs(dy) else { return false }
            begin()
            return true
        }
        guard swiping else { return false }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            settle()
            if !hovering { unwatchScroll() }
            return true
        }
        // Finger movement, whichever way "natural scrolling" is set: left is negative.
        move(to: offset + (inverted ? dx : -dx))
        return true
    }

    private func begin() {
        swiping = true
        base = offset
        openRow = entry.id
    }

    /// Follows the hand; past the full width either way it gives a little, as a rubber band.
    private func move(to x: CGFloat) {
        offset = x < -width ? -width + (x + width) / 4 : x > width ? width + (x - width) / 4 : x
    }

    private func settle() {
        swiping = false
        if abs(offset) > width * Self.fullSwipe {
            if offset < 0 { delete() } else { toggleHidden() }
        } else if abs(offset) > Self.reveal / 2 {
            withAnimation(.smooth(duration: 0.25)) { offset = offset < 0 ? -Self.reveal : Self.reveal }
            openRow = entry.id
        } else {
            close()
        }
    }

    private func close() {
        withAnimation(.smooth(duration: 0.25)) { offset = 0 }
        if openRow == entry.id { openRow = nil }
    }

    private func delete() {
        withAnimation(.smooth(duration: 0.2)) { offset = -width }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            withAnimation(.smooth(duration: 0.25)) { model.deleteLoudnessEntry(entry) }
        }
    }

    /// Hiding slides the row off to the right and away (unless hidden rows are on show; then it stays, dimmed).
    private func toggleHidden() {
        let hide = !entry.hidden
        if openRow == entry.id { openRow = nil }
        if hide, !showsHidden {
            withAnimation(.smooth(duration: 0.2)) { offset = width }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                withAnimation(.smooth(duration: 0.25)) {
                    model.setLoudnessEntryHidden(entry, true)
                    offset = 0
                }
            }
        } else {
            withAnimation(.smooth(duration: 0.25)) {
                offset = 0
                model.setLoudnessEntryHidden(entry, hide)
            }
        }
    }

    /// "Today 14:32 · 3:41", led by "Hidden" for a hidden one.
    private var details: String {
        let cal = Calendar.current
        let time = entry.started.formatted(date: .omitted, time: .shortened)
        let day = cal.isDateInToday(entry.started) ? L("Today")
            : cal.isDateInYesterday(entry.started) ? L("Yesterday")
            : entry.started.formatted(.dateTime.day().month(.abbreviated))
        let line = "\(day) \(time) · \(LoudnessTab.duration(entry.seconds))"
        return entry.hidden ? "\(L("Hidden")) · \(line)" : line
    }
}

/// The button a swipe uncovers. Grey while the swipe has only just begun; its colour once letting go would
/// keep it open, as Spotify does. Lit up under the pointer once it's standing still.
private struct SwipeAction: View {
    let title: String
    let symbol: String
    let color: Color
    let width: CGFloat
    let armed: Bool
    let interactive: Bool
    let perform: () -> Void
    @State private var hovering = false

    var body: some View {
        let lit = hovering && interactive && armed
        Button(action: perform) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(armed ? color : Color.primary.opacity(0.12))
                    .brightness(lit ? 0.08 : 0)
                Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(armed ? Color.white : Color.secondary)
                    .scaleEffect(lit ? 1.1 : 1)
                    .fixedSize()
                    .opacity(width > 36 ? 1 : 0)
            }
            .animation(.easeOut(duration: 0.15), value: armed)
            .animation(.easeOut(duration: 0.15), value: lit)
            .frame(width: max(width - 4, 0))
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
    }
}

/// One saved measurement: its numbers and, for ones saved from 4.3 on, its loudness over time.
struct LoudnessEntryPage: View {
    let entry: LoudnessEntry

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Measurement")
            Divider()
            VStack(spacing: 8) {
                Card {
                    VStack(spacing: 2) {
                        Text(entry.title).font(.system(size: 15, weight: .semibold))
                            .lineLimit(2).multilineTextAlignment(.center)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(LoudnessTab.number(entry.integrated))
                                .font(.system(size: 44, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(LoudnessTab.color(entry.integrated - entry.target))
                            Text("LUFS").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        }
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)

                    if let curve = entry.curve, curve.values.count >= 2 {
                        LoudnessTimeline(curve: curve, target: entry.target, height: 96, showsTimes: true)
                            .padding(.top, 22)
                        if let loudest = curve.loudest {
                            Text(L("Loudest at %@ · %@ LUFS", LoudnessTab.duration(loudest.time),
                                   LoudnessTab.number(loudest.lufs)))
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 2)
                        }
                    }

                    Divider().padding(.vertical, 4)
                    HStack(alignment: .top, spacing: 0) {
                        stat("Range (LU)", entry.range.map(LoudnessTab.number), unit: "LU")
                        stat("True Peak", entry.truePeak.map(LoudnessTab.number), unit: "dBTP",
                             warn: (entry.truePeak ?? -100) > -1)
                    }
                    HStack(alignment: .top, spacing: 0) {
                        stat("Target", LoudnessTarget.format(entry.target), unit: "LUFS")
                        stat("Source", entry.source ?? L("All apps"), unit: "")
                    }
                    .padding(.top, 4)
                }
            }
            .padding(12)
        }
    }

    /// "Today 14:32 · 3:41"
    private var subtitle: String {
        let cal = Calendar.current
        let time = entry.started.formatted(date: .omitted, time: .shortened)
        let day = cal.isDateInToday(entry.started) ? L("Today")
            : cal.isDateInYesterday(entry.started) ? L("Yesterday")
            : entry.started.formatted(.dateTime.day().month(.abbreviated).year())
        return "\(day) \(time) · \(LoudnessTab.duration(entry.seconds))"
    }

    private func stat(_ title: String, _ value: String?, unit: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(L(title)).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value ?? "–")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(value == nil ? .secondary : warn ? Theme.loud : .primary)
                if value != nil, !unit.isEmpty { Text(unit).font(.system(size: 10)).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
