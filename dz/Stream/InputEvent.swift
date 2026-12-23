//
//  InputEvent.swift
//  dz
//
//  Input travels on dz's own channel, not inside the video protocol, which is
//  the whole reason Fn and gestures can work at all: nothing here has to fit a
//  game-streaming packet layout that only carries Windows virtual key codes.
//
//  A key event carries both a hardware keycode and, when the client has one,
//  the character that key produced. The character path preserves what the
//  keyboard layout and input method decided; the keycode path preserves
//  shortcuts that care about physical keys.
//

import Foundation
import CoreGraphics

struct InputEvent: Codable, Equatable {
    enum Kind: String, Codable {
        case keyDown, keyUp, flagsChanged
        case mouseMove, mouseDown, mouseUp, mouseDrag
        case scroll
        /// A pinch or rotate on the trackpad.
        case magnify
        /// A trackpad swipe. dx and dy carry the direction at unit scale.
        case gesture
    }

    var kind: Kind
    /// Hardware keycode, or the mouse button number.
    var code: UInt16 = 0
    /// CGEventFlags raw value for modifiers and, notably, the Fn bit.
    var flags: UInt64 = 0
    /// Cursor position in the session's coordinate space.
    var x: Double = 0
    var y: Double = 0
    var dx: Double = 0
    var dy: Double = 0
    /// Scroll phase and momentum, so the host can post a real trackpad scroll
    /// rather than a mouse wheel. Without these, momentum scrolling and
    /// rubber-banding do not happen at all.
    var phase: UInt8 = 0
    var momentumPhase: UInt8 = 0
    /// True for scrolls that came from a trackpad, which is what makes macOS
    /// treat them as pixel-precise and accelerated.
    var continuous: Bool = false
    /// Pinch amount for a magnification gesture.
    var magnification: Double = 0
    /// Client -> host: this event is relative-only pointer motion (the old
    /// locked mode). The host uses the current cursor location and the delta
    /// fields instead of x/y. The confined visible pointer sends x/y plus
    /// deltas with this false, so desktop apps follow the position and games
    /// can still read the deltas.
    var pointerConfined: Bool = false
    /// Held-down repeats, so the host can repeat at its own rate.
    var isRepeat: Bool = false
    /// Monotonic send time, for latency measurement.
    var timestampMicros: UInt64 = 0

    var isKey: Bool { kind == .keyDown || kind == .keyUp || kind == .flagsChanged }
    var isMouse: Bool { !isKey && kind != .scroll && kind != .gesture }
}

// MARK: – packed wire format
/// The pointer and key events, packed.
///
/// A JSON mouse move is 267 bytes and almost all of it is the same key names
/// over and over; this form is 24 and carries the same fields, byte aligned so
/// every offset is readable in a hexdump. Positions are u16 across the window,
/// which is finer than half precision at any size this streams, and deltas are
/// quarter pixels.
extension InputEvent {
    /// Marks a frame as a packed event. JSON always starts with '{'.
    static let packedMagic: UInt8 = 0xB1
    /// Magic byte plus the twenty-three bytes an event occupies, padded to a
    /// multiple of four.
    static let packedSize = 24

    private static let kinds: [Kind] = [.keyDown, .keyUp, .flagsChanged, .mouseMove,
                                        .mouseDown, .mouseUp, .mouseDrag, .scroll,
                                        .magnify, .gesture]

    /// One event, without its magic byte.
    var packed: [UInt8] {
        var out = [UInt8](repeating: 0, count: Self.packedSize - 1)
        out[0] = UInt8(Self.kinds.firstIndex(of: kind) ?? 0)
        Self.store(UInt16(truncatingIfNeeded: code), into: &out, at: 1)
        Self.store(UInt32(truncatingIfNeeded: flags) & 0xFF_FF_FF, into: &out, at: 3)
        Self.store(Self.quantise(x), into: &out, at: 6)
        Self.store(Self.quantise(y), into: &out, at: 8)
        Self.store(Int16(clamping: Int((dx * 4).rounded())), into: &out, at: 10)
        Self.store(Int16(clamping: Int((dy * 4).rounded())), into: &out, at: 12)
        out[14] = phase
        out[15] = min(momentumPhase, 3)
        out[16] = (continuous ? 1 : 0) | (pointerConfined ? 2 : 0) | (isRepeat ? 4 : 0)
        Self.store(Int16(clamping: Int((magnification * 10_000).rounded())), into: &out, at: 17)
        Self.store(UInt32(truncatingIfNeeded: timestampMicros / 1000), into: &out, at: 19)
        return out
    }

    static func unpack(_ body: ArraySlice<UInt8>) -> InputEvent? {
        guard body.count >= packedSize - 1 else { return nil }
        let bytes = Array(body)
        var out = InputEvent(kind: kinds[Int(bytes[0]) % kinds.count])
        out.code = load(UInt16.self, from: bytes, at: 1)
        out.flags = UInt64(load(UInt32.self, from: bytes, at: 3) & 0xFF_FF_FF)
        out.x = dequantise(load(UInt16.self, from: bytes, at: 6))
        out.y = dequantise(load(UInt16.self, from: bytes, at: 8))
        out.dx = Double(load(Int16.self, from: bytes, at: 10)) / 4
        out.dy = Double(load(Int16.self, from: bytes, at: 12)) / 4
        out.phase = bytes[14]
        out.momentumPhase = bytes[15]
        out.continuous = bytes[16] & 1 != 0
        out.pointerConfined = bytes[16] & 2 != 0
        out.isRepeat = bytes[16] & 4 != 0
        out.magnification = Double(load(Int16.self, from: bytes, at: 17)) / 10_000
        out.timestampMicros = UInt64(load(UInt32.self, from: bytes, at: 19)) * 1000
        return out
    }

    private static func quantise(_ value: Double) -> UInt16 {
        let scaled = (value * 65_535).rounded()
        return UInt16(clamping: Int(scaled.isFinite ? scaled : 0))
    }
    private static func dequantise(_ value: UInt16) -> Double { Double(value) / 65_535 }

    private static func store<T: FixedWidthInteger>(_ value: T, into bytes: inout [UInt8], at offset: Int) {
        withUnsafeBytes(of: value.littleEndian) { raw in
            for index in 0..<raw.count { bytes[offset + index] = raw[index] }
        }
    }
    private static func load<T: FixedWidthInteger>(_ type: T.Type, from bytes: [UInt8], at offset: Int) -> T {
        var value: T = 0
        withUnsafeMutableBytes(of: &value) { raw in
            for index in 0..<MemoryLayout<T>.size { raw[index] = bytes[offset + index] }
        }
        return T(littleEndian: value)
    }
}

/// How the client hands its pointer to the session.
enum PointerCapture {
    /// A drawn pointer is confined to the window; the host gets its absolute
    /// position and the deltas, so desktop apps follow it and captured games
    /// still read relative motion.
    case locked
    /// Cursor is visible and the host is told where it is: for normal desktop use.
    case free
}
