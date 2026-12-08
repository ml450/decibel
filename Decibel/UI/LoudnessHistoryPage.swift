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

/// Past loudness measurements, newest first. Right-click one to delete it.
struct LoudnessHistoryPage: View {
    @Environment(AppModel.self) private var model

    /// Room for seven rows (and half of the next, so it reads as scrollable); more scroll.
    private static let rowHeight: CGFloat = 52
    private static let visibleRows = 7

    private func rows(_ entries: [LoudnessEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                if i > 0 { Divider() }
                HistoryRow(entry: e).frame(height: Self.rowHeight)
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
                            Text("Each one you make is kept here.")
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
        alert.messageText = "Clear the history?"
        alert.informativeText = "All saved loudness measurements are deleted. This can't be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        withAnimation(.smooth(duration: 0.25)) { model.clearLoudnessHistory() }
    }
}

private struct HistoryRow: View {
    @Environment(AppModel.self) private var model
    let entry: LoudnessEntry

    var body: some View {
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
        .contentShape(Rectangle())
        .contextMenu {
            Button("Delete", role: .destructive) {
                withAnimation(.smooth(duration: 0.25)) { model.deleteLoudnessEntry(entry) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "Today 14:32 · 3:41 · Target −14"
    private var details: String {
        let cal = Calendar.current
        let time = entry.started.formatted(date: .omitted, time: .shortened)
        let day = cal.isDateInToday(entry.started) ? "Today"
            : cal.isDateInYesterday(entry.started) ? "Yesterday"
            : entry.started.formatted(.dateTime.day().month(.abbreviated))
        let target = LoudnessTarget.format(entry.target)
        return "\(day) \(time) · \(LoudnessTab.duration(entry.seconds)) · Target \(target)"
    }
}
