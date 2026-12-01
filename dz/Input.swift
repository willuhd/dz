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
        "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39,
        ",": 43, ".": 47, "/": 44, "`": 50,
    ]
    /// One row per physical key, which is not alphabetical.
    private static let single: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37,
        "j": 38, "k": 40, "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25,
        "7": 26, "8": 28, "0": 29,
    ]
    static func code(for name: String) -> UInt16? {
        let key = name.trimmingCharacters(in: .whitespaces).lowercased()
        if let code = named[key] { return code }
        if key.count == 1, let character = key.first, let code = single[character] { return code }
        return nil
    }
    static let examples = "return, escape, tab, space, delete, up, down, left, right, home, end, pageup, pagedown, f1-f12, a-z, 0-9"
}

// MARK: – event input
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
func routeMouse(_ e: CGEvent, wid: UInt32, pid: Int32, local: CGPoint, clickState: Int64, group: Int64) {
    tagSynthetic(e)
    if let fn = Sky.shared.CGEventSetWindowLocationFn {
        _ = fn(e, local)
    }
    let F = { (v: Int) -> CGEventField in CGEventField(rawValue: UInt32(v))! }
    e.setIntegerValueField(CGEventField(rawValue: 1)!, value: clickState)
    e.setIntegerValueField(CGEventField(rawValue: 2)!, value: 0)
    e.setIntegerValueField(CGEventField(rawValue: 7)!, value: 3)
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
    guard let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                          mouseCursorPosition: screen, mouseButton: .left) else { return }
    tagSynthetic(e)
    if bg {
        routeMouse(e, wid: wid, pid: pid, local: local, clickState: 0, group: group)
        postToPid(e, pid: pid)
    } else {
        e.post(tap: .cghidEventTap)
    }
}
func postKey(_ code: UInt16, pid: Int32, bg: Bool, holdMs: Int, flags: CGEventFlags = [], char: String? = nil) {
    if let dn = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
        tagSynthetic(dn)
        dn.flags = flags
        if let c = char { keyboardSetUnicode(dn, c) }
        if bg { postToPid(dn, pid: pid) } else { dn.post(tap: .cghidEventTap) }
    }
    usleep(UInt32(max(holdMs, 0) * 1000))
    if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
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
        if ch == "\n" || ch == "\r" { postKey(36, pid: pid, bg: bg, holdMs: 15); continue }
        if ch == "\t" { postKey(48, pid: pid, bg: bg, holdMs: 15); continue }
        for chunk in utf16Chunks(String(ch)) {
            var u = chunk
            guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { continue }
            tagSynthetic(dn); tagSynthetic(up)
            dn.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
            up.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
            if bg { postToPid(dn, pid: pid); postToPid(up, pid: pid) }
            else { dn.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap) }
        }
        usleep(4_000)
    }
}

