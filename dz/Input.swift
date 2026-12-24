import CoreGraphics
import Darwin
import Foundation

// MARK: – key names
/// Named keys, so a caller does not have to carry the table.
///
/// These are the ANSI codes: a key is a position on the keyboard, and the
/// host's layout still decides what pressing it types.
enum KeyNames {
    private static let named: [String: UInt16] = [
        "return": 36, "enter": 76, "tab": 48, "space": 49,
        "delete": 51, "backspace": 51, "forwarddelete": 117,
        "escape": 53, "esc": 53, "capslock": 57, "help": 114,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]
    /// One row per physical key, which is not alphabetical.
    private static let single: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37,
        "j": 38, "k": 40, "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25,
        "7": 26, "8": 28, "0": 29,
        " ": 49, "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41,
        "'": 39, ",": 43, ".": 47, "/": 44, "`": 50,
    ]
    /// What those same keys type with shift held.
    private static let shifted: [Character: UInt16] = [
        "~": 50, "!": 18, "@": 19, "#": 20, "$": 21, "%": 23, "^": 22,
        "&": 26, "*": 28, "(": 25, ")": 29, "_": 27, "+": 24, "{": 33,
        "}": 30, "|": 42, ":": 41, "\"": 39, "<": 43, ">": 47, "?": 44,
    ]
    static func code(for name: String) -> UInt16? {
        let key = name.trimmingCharacters(in: .whitespaces).lowercased()
        if let code = named[key] { return code }
        if key.count == 1, let character = key.first, let code = single[character] { return code }
        return nil
    }

    struct TypingKey {
        let code: UInt16
        let shift: Bool
    }

    /// The key that types this character on the ANSI layout.
    ///
    /// Typing posts a keycode as well as the text, because an app that reads
    /// keycodes saw nothing at all in a character-only event.
    static func typingKey(for character: Character) -> TypingKey? {
        if let code = single[character] { return TypingKey(code: code, shift: false) }
        if let code = shifted[character] { return TypingKey(code: code, shift: true) }
        let lowered = Character(String(character).lowercased())
        if lowered != character, let code = single[lowered] { return TypingKey(code: code, shift: true) }
        return nil
    }
    static let examples = "return, escape, tab, space, delete, up, down, left, right, home, end, pageup, pagedown, f1-f12, a-z, 0-9"
}

// MARK: – event input
/// A HID system source, so synthetic events are treated like the keyboard's
/// own by the system hotkey machinery. A null source is not.
func hidEventSource() -> CGEventSource? { CGEventSource(stateID: .hidSystemState) }
/// ASCII "DZ01". Written into every synthetic event so dz's own human input
/// monitor can tell agent input from the user's.
let dzSyntheticEventTag: Int64 = 0x445A3031
func tagSynthetic(_ e: CGEvent) {
    e.setIntegerValueField(.eventSourceUserData, value: dzSyntheticEventTag)
}

@discardableResult
func postToPid(_ e: CGEvent, pid: Int32) -> Int32 {
    if let fn = Sky.shared.SLEventPostToPid { return fn(pid, e) }
    e.postToPid(pid)
    return 0
}
/// Stamps an event the way a real click is stamped, for delivery into a window
/// that is not frontmost.
///
/// `phase` marks where the event sits in the gesture: 1 the primer press, 2 the
/// move and the primer release, 3 the click itself. A click that arrives with
/// no gesture behind it is dropped by some targets as a synthetic event.
func routeMouse(_ e: CGEvent, wid: UInt32, pid: Int32, local: CGPoint,
                clickState: Int64, phase: Int64, group: Int64) {
    tagSynthetic(e)
    if let fn = Sky.shared.CGEventSetWindowLocationFn {
        _ = fn(e, local)
    }
    let F = { (v: Int) -> CGEventField in CGEventField(rawValue: UInt32(v))! }
    e.setIntegerValueField(F(0), value: phase)
    e.setIntegerValueField(.mouseEventClickState, value: clickState)
    e.setIntegerValueField(F(3), value: 0)
    // NSEventSubtypeTouch: this is what makes AppKit read the event's window
    // number out of field 51 rather than looking for one on the pointer.
    e.setIntegerValueField(F(7), value: 3)
    // Pressure is a double: written as an integer zero it is a press that
    // never happened, and a web view will not turn that into a click.
    switch e.type {
    case .leftMouseDown, .rightMouseDown, .otherMouseDown,
         .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        e.setDoubleValueField(.mouseEventPressure, value: 1)
    default:
        e.setDoubleValueField(.mouseEventPressure, value: 0)
    }
    // Fields the window server uses and does not document: the window the
    // event belongs to, the group it arrived in, and the pid it is aimed at.
    // They are what delivers the event to a window that is not frontmost.
    e.setIntegerValueField(F(51), value: Int64(wid))
    e.setIntegerValueField(F(58), value: group)
    e.setIntegerValueField(F(91), value: Int64(wid))
    e.setIntegerValueField(F(92), value: Int64(wid))
    e.setIntegerValueField(F(40), value: Int64(pid))
}
func warpCursor(to p: CGPoint) {
    CGWarpMouseCursorPosition(p)
    CGAssociateMouseAndMouseCursorPosition(1)
}
func postMouseMoved(pid: Int32, wid: UInt32, local: CGPoint, screen: CGPoint, bg: Bool, group: Int64) {
    guard let e = CGEvent(mouseEventSource: hidEventSource(), mouseType: .mouseMoved,
                          mouseCursorPosition: screen, mouseButton: .left) else { return }
    tagSynthetic(e)
    if bg {
        Sky.shared.beginBackgroundInput(pid: pid, wid: wid)
        routeMouse(e, wid: wid, pid: pid, local: local, clickState: 0, phase: 2, group: group)
        postToPid(e, pid: pid)
    } else {
        e.post(tap: .cghidEventTap)
    }
}
/// Sleeps in short slices so a preempted input action stops promptly.
func sleepUnlessCancelled(_ microseconds: UInt32) -> Bool {
    var remaining = microseconds
    while remaining > 0 {
        if InputGate.shared.isCancelled() { return false }
        let slice = min(remaining, 10_000)
        usleep(slice)
        remaining -= slice
    }
    return !InputGate.shared.isCancelled()
}

func postKey(_ code: UInt16, pid: Int32, bg: Bool, holdMs: Int, flags: CGEventFlags = [], char: String? = nil) {
    if InputGate.shared.isCancelled() { return }
    let source = hidEventSource()
    if let dn = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) {
        tagSynthetic(dn)
        dn.flags = flags
        if let c = char { keyboardSetUnicode(dn, c) }
        if bg { postToPid(dn, pid: pid) } else { dn.post(tap: .cghidEventTap) }
    }
    _ = sleepUnlessCancelled(UInt32(max(holdMs, 0) * 1000))
    if let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
        tagSynthetic(up)
        up.flags = flags
        if let c = char { keyboardSetUnicode(up, c) }
        if bg { postToPid(up, pid: pid) } else { up.post(tap: .cghidEventTap) }
    }
}
func keyboardSetUnicode(_ e: CGEvent, _ s: String) {
    let units = Array(s.utf16)
    guard !units.isEmpty else { return }
    units.withUnsafeBufferPointer { buf in
        e.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress!)
    }
}
func utf16Chunks(_ s: String, limit: Int = 16) -> [[UniChar]] {
    var chunks: [[UniChar]] = []
    var cur: [UniChar] = []
    for ch in s {
        let units = Array(String(ch).utf16)
        if !cur.isEmpty && cur.count + units.count > limit { chunks.append(cur); cur = [] }
        cur.append(contentsOf: units)
        if cur.count >= limit { chunks.append(cur); cur = [] }
    }
    if !cur.isEmpty { chunks.append(cur) }
    return chunks
}
func typeText(_ text: String, pid: Int32, bg: Bool) {
    for ch in text {
        if InputGate.shared.isCancelled() { break }
        if ch == "\n" || ch == "\r" { postKey(36, pid: pid, bg: bg, holdMs: 15); continue }
        if ch == "\t" { postKey(48, pid: pid, bg: bg, holdMs: 15); continue }
        // A keycode as well as the text: an app that reads keycodes saw nothing
        // in a character-only event carrying virtualKey 0, which is why typing
        // into a web page did nothing while its shortcuts worked.
        if let key = KeyNames.typingKey(for: ch) {
            postCharacter(key, text: String(ch), pid: pid, bg: bg)
            if !sleepUnlessCancelled(4_000) { break }
            continue
        }
        // Off the ANSI layout, so characters are all a posted event can carry.
        let source = hidEventSource()
        for chunk in utf16Chunks(String(ch)) {
            var u = chunk
            guard let dn = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { continue }
            tagSynthetic(dn); tagSynthetic(up)
            dn.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
            up.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
            if bg { postToPid(dn, pid: pid); postToPid(up, pid: pid) }
            else { dn.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap) }
        }
        if !sleepUnlessCancelled(4_000) { break }
    }
}

/// One character, as the key that types it, carrying its text as well.
private func postCharacter(_ key: KeyNames.TypingKey, text: String, pid: Int32, bg: Bool) {
    let flags: CGEventFlags = key.shift ? .maskShift : []
    let source = hidEventSource()
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: false) else { return }
    tagSynthetic(down); tagSynthetic(up)
    down.flags = flags
    up.flags = flags
    var units = Array(text.utf16)
    down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    if bg { postToPid(down, pid: pid); postToPid(up, pid: pid) }
    else { down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap) }
}

