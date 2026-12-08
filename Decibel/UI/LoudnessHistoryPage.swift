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

/// Past loudness measurements, newest first. Swipe one left (two fingers, or drag) to delete it, as in
/// Mail; right-click works too.
struct LoudnessHistoryPage: View {
    @Environment(AppModel.self) private var model
    /// The row swiped open; opening another closes it.
    @State private var openRow: Int64? =
        CommandLine.arguments.contains("--snapshot") && CommandLine.arguments.contains("swiped") ? -1 : nil

    /// Room for seven rows (and half of the next, so it reads as scrollable); more scroll.
    private static let rowHeight: CGFloat = 52
    private static let visibleRows = 7

    private func rows(_ entries: [LoudnessEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                if i > 0 { Divider() }
                HistoryRow(entry: e, openRow: $openRow, snapshotOpen: openRow == -1 && i == 0)
                    .frame(height: Self.rowHeight)
            }
        }
    }

    var body: some View {
        let entries = model.loudnessHistory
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
                        if entries.count > Self.visibleRows {
                            ScrollView { rows(entries) }
                                .frame(height: CGFloat(Self.visibleRows) * Self.rowHeight + Self.rowHeight / 2)
                        } else {
                            rows(entries)
                        }
                    }
                    Button("Clear History", role: .destructive) { confirmClear() }
                        .buttonStyle(.pill(.destructive, wide: true))
                }
            }
            .padding(12)
        }
        .animation(.smooth(duration: 0.25), value: entries)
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
    let entry: LoudnessEntry
    @Binding var openRow: Int64?
    var snapshotOpen = false

    /// How far the row slides to show its Delete button; past `fullSwipe` of the row's width it just goes.
    private static let reveal: CGFloat = 76
    private static let fullSwipe: CGFloat = 0.6

    @State private var offset: CGFloat = 0
    @State private var base: CGFloat = 0
    @State private var width: CGFloat = 300
    @State private var hovering = false
    @State private var swiping = false
    @State private var monitor: Any?

    var body: some View {
        ZStack(alignment: .trailing) {
            // Behind the row: the red Delete, as wide as the row has slid.
            if offset < 0 {
                Button { delete() } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red)
                        Text("Delete").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .lineLimit(1).fixedSize()
                            .opacity(-offset > 44 ? 1 : 0)
                    }
                    .frame(width: -offset - 4)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete")
            }
            content
                .offset(x: offset)
        }
        .clipped()
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .gesture(drag)
        .onTapGesture { if offset != 0 { close() } }
        .onHover { inside in
            hovering = inside
            if inside { watchScroll() } else if !swiping { unwatchScroll() }
        }
        .onChange(of: openRow) { _, row in if row != entry.id, offset != 0, !swiping { close() } }
        .onDisappear { unwatchScroll() }
        .onAppear { if snapshotOpen { offset = -Self.reveal } }
        .contextMenu {
            Button("Delete", role: .destructive) { delete() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: L("Delete")) { delete() }
    }

    private var content: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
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
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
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
            guard hovering, abs(dx) > abs(dy) else { return false }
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

    /// Follows the hand; past the full width it gives a little, as a rubber band.
    private func move(to x: CGFloat) {
        let limit = -width
        offset = x > 0 ? 0 : x < limit ? limit + (x - limit) / 4 : x
    }

    private func settle() {
        swiping = false
        if -offset > width * Self.fullSwipe {
            delete()
        } else if -offset > Self.reveal / 2 {
            withAnimation(.smooth(duration: 0.25)) { offset = -Self.reveal }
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

    /// "Today 14:32 · 3:41 · Target −14"
    private var details: String {
        let cal = Calendar.current
        let time = entry.started.formatted(date: .omitted, time: .shortened)
        let day = cal.isDateInToday(entry.started) ? L("Today")
            : cal.isDateInYesterday(entry.started) ? L("Yesterday")
            : entry.started.formatted(.dateTime.day().month(.abbreviated))
        let target = LoudnessTarget.format(entry.target)
        return "\(day) \(time) · \(LoudnessTab.duration(entry.seconds)) · \(L("Target")) \(target)"
    }
}
