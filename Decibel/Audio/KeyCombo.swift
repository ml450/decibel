import AppKit
import Carbon.HIToolbox

/// A shortcut of one or two keys, any keys: ⌃, ⌥A, A S. Opening the panel can also ask for a few taps of
/// it (⌃⌃). Modifier keys count once whichever side was pressed.
struct KeyCombo: Codable, Equatable {
    struct Key: Codable, Hashable {
        var code: UInt16
        /// What the key showed when it was recorded (letters and such; modifiers and special keys have
        /// their own symbols).
        var label: String = ""
    }

    var keys: [Key]
    /// How many taps of it (1 for a plain press).
    var taps: Int = 1

    static let maxKeys = 2

    var codes: Set<UInt16> { Set(keys.map(\.code)) }

    /// Control, tapped twice: how Decibel opens unless changed.
    static let controlTwice = KeyCombo(keys: [Key(code: UInt16(kVK_Control))], taps: 2)
    /// Control, held: how it pins unless changed.
    static let controlHeld = KeyCombo(keys: [Key(code: UInt16(kVK_Control))])

    /// ⌃⌥⇧⌘ first, in macOS's order, then the others as pressed.
    var sortedKeys: [Key] {
        keys.sorted { (Self.modifierOrder[$0.code] ?? 9) < (Self.modifierOrder[$1.code] ?? 9) }
    }

    /// ⌃⌃, ⌥A, ⌘F5: once per tap.
    var display: String {
        let once = sortedKeys.map { Self.symbol(for: $0) }.joined()
        return String(repeating: once, count: max(1, taps))
    }

    var isModifiersOnly: Bool { keys.allSatisfy { Self.isModifier($0.code) } }

    // MARK: Keys

    private static let modifierOrder: [UInt16: Int] = [
        UInt16(kVK_Function): 0, UInt16(kVK_Control): 1, UInt16(kVK_Option): 2, UInt16(kVK_Shift): 3, UInt16(kVK_Command): 4,
    ]

    /// Left and right Control (and the others) are the same key here.
    static func normalized(_ code: UInt16) -> UInt16 {
        switch Int(code) {
        case kVK_RightControl: UInt16(kVK_Control)
        case kVK_RightOption: UInt16(kVK_Option)
        case kVK_RightShift: UInt16(kVK_Shift)
        case kVK_RightCommand: UInt16(kVK_Command)
        default: code
        }
    }

    static func isModifier(_ code: UInt16) -> Bool { modifierFlag(code) != nil }

    /// The flag a modifier key sets, to tell from a flagsChanged event whether it went down or up.
    static func modifierFlag(_ code: UInt16) -> NSEvent.ModifierFlags? {
        switch Int(normalized(code)) {
        case kVK_Control: .control
        case kVK_Option: .option
        case kVK_Shift: .shift
        case kVK_Command: .command
        case kVK_Function: .function
        default: nil
        }
    }

    static func symbol(for key: Key) -> String {
        switch Int(key.code) {
        case kVK_Control: "⌃"
        case kVK_Option: "⌥"
        case kVK_Shift: "⇧"
        case kVK_Command: "⌘"
        case kVK_Function: "fn"
        case kVK_Space: "␣"
        case kVK_Return, kVK_ANSI_KeypadEnter: "↩"
        case kVK_Tab: "⇥"
        case kVK_Delete: "⌫"
        case kVK_ForwardDelete: "⌦"
        case kVK_Escape: "⎋"
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_UpArrow: "↑"
        case kVK_DownArrow: "↓"
        case kVK_Home: "↖"
        case kVK_End: "↘"
        case kVK_PageUp: "⇞"
        case kVK_PageDown: "⇟"
        case kVK_F1: "F1"
        case kVK_F2: "F2"
        case kVK_F3: "F3"
        case kVK_F4: "F4"
        case kVK_F5: "F5"
        case kVK_F6: "F6"
        case kVK_F7: "F7"
        case kVK_F8: "F8"
        case kVK_F9: "F9"
        case kVK_F10: "F10"
        case kVK_F11: "F11"
        case kVK_F12: "F12"
        default: key.label.isEmpty ? "?" : key.label
        }
    }

    /// What a key event's key reads as, for keys without a symbol of their own.
    static func label(of event: NSEvent) -> String {
        guard event.type == .keyDown || event.type == .keyUp else { return "" }
        let text = (event.charactersIgnoringModifiers ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.uppercased()
    }

    // MARK: Saved

    /// The saved one; `fallback` if none was ever saved; nil if it was turned off.
    static func load(_ name: String, fallback: KeyCombo) -> KeyCombo? {
        guard let data = UserDefaults.standard.data(forKey: name) else { return fallback }
        if data.isEmpty { return nil }
        return (try? JSONDecoder().decode(KeyCombo.self, from: data)) ?? fallback
    }

    static func save(_ combo: KeyCombo?, as name: String) {
        UserDefaults.standard.set(combo.flatMap { try? JSONEncoder.stable.encode($0) } ?? Data(), forKey: name)
    }
}

/// Which keys are down right now, from key and modifier events (left and right modifiers as one), and
/// which were down together since everything was last let go.
struct HeldKeys {
    private(set) var held: Set<UInt16> = []
    /// Every key down at some point since all were last up (the "chord" being played).
    private(set) var chord: Set<UInt16> = []
    private(set) var chordStart: TimeInterval = 0

    enum Change { case down(UInt16), up(UInt16), none }

    /// `flags`: for a modifier key, whether its flag is now set (so down or up).
    mutating func feed(code raw: UInt16, isModifier: Bool, flagSet: Bool, keyDown: Bool, at t: TimeInterval) -> Change {
        let code = KeyCombo.normalized(raw)
        let down = isModifier ? flagSet : keyDown
        if down {
            guard !held.contains(code) else { return .none }   // key repeat
            if held.isEmpty { chord = []; chordStart = t }
            held.insert(code)
            chord.insert(code)
            return .down(code)
        } else {
            guard held.remove(code) != nil else { return .none }
            return .up(code)
        }
    }

    mutating func reset() {
        held = []
        chord = []
    }
}

/// Spots a combo being played: pressed (one tap: as soon as its keys are all down, nothing else with
/// them) or tapped a few times quickly (each tap short, nothing else between).
struct ComboDetector {
    var combo: KeyCombo
    private var keys = HeldKeys()
    private var tapsSoFar = 0
    private var lastTap: TimeInterval?
    private var firedThisChord = false
    /// A click came while keys were down: this chord isn't a tap.
    private var spoiled = false

    init(combo: KeyCombo) { self.combo = combo }

    /// True when the combo has just been played.
    mutating func feed(code: UInt16, isModifier: Bool, flagSet: Bool, keyDown: Bool, at t: TimeInterval) -> Bool {
        let change = keys.feed(code: code, isModifier: isModifier, flagSet: flagSet, keyDown: keyDown, at: t)
        let target = combo.codes
        switch change {
        case .none:
            return false
        case .down:
            if combo.taps <= 1, keys.held == target, !firedThisChord {
                firedThisChord = true
                return true
            }
            return false
        case .up:
            guard keys.held.isEmpty else { return false }
            defer { firedThisChord = false; spoiled = false }
            guard combo.taps > 1 else { return false }
            guard keys.chord == target, !spoiled, t - keys.chordStart <= DoubleControl.maxHold else {
                tapsSoFar = 0
                lastTap = nil
                return false
            }
            if let last = lastTap, t - last <= DoubleControl.maxGap { tapsSoFar += 1 } else { tapsSoFar = 1 }
            lastTap = t
            if tapsSoFar >= combo.taps {
                tapsSoFar = 0
                lastTap = nil
                return true
            }
            return false
        }
    }

    /// A click (Control-click, say): not a tap.
    mutating func interrupt() {
        if !keys.held.isEmpty { spoiled = true }
        tapsSoFar = 0
        lastTap = nil
    }
}
