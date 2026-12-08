import AppKit
import SwiftUI

/// A name being edited in place: Return or clicking away keeps it, Escape puts the old one back.
struct RenameField: View {
    let current: String
    var font: Font = .system(size: 13)
    var alignment: TextAlignment = .leading
    let commit: (String) -> Void
    let done: () -> Void

    @State private var draft = ""
    @State private var finished = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $draft)
            .textFieldStyle(.plain)
            .font(font)
            .multilineTextAlignment(alignment)
            .focused($focused)
            .onAppear {
                draft = current
                NSApp.activate(ignoringOtherApps: true)
                DispatchQueue.main.async { focused = true }
            }
            .onSubmit { finish(keep: true) }
            .onExitCommand { finish(keep: false) }
            .onChange(of: focused) { _, now in if !now { finish(keep: true) } }
    }

    private func finish(keep: Bool) {
        guard !finished else { return }
        finished = true
        if keep, draft != current { commit(draft) }
        done()
    }
}
