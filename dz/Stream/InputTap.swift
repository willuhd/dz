//
//  InputTap.swift
//  dz
//
//  Captures keyboard and gesture events before the local system acts on them.
//
//  The app cannot simply observe events and forward them. Command-Space opens
//  the local Spotlight, Control-arrow switches the local desktop, and a three
//  finger swipe moves the local window, all before or regardless of what the
//  view sees. Those are system gestures, and the only way to stop them is to
//  take the event out of the stream: a session tap that returns nothing for
//  everything it forwards.
//
//  Events are read in their window-server form, which also avoids a mapping
//  problem on the AppKit side: NSEvent numbers gesture phases differently from
//  CGSGesturePhase, so a magnify read from NSEvent could never carry the phase
//  the host needs. Here the value is already in the form that is posted.
//

import Cocoa
import CoreGraphics

final class InputTap {
    /// The tap outlives every view that installs it.
    ///
    /// The callback reaches back through an opaque pointer, so a tap whose
    /// object was released while the run loop still held the source would call
    /// into freed memory. Keeping one instance for the process removes that
    /// whole class of crash; starting and stopping only toggles whether it
    /// captures.
    static let shared = InputTap()

    /// Called for every event that is being taken off the local system.
    var onEvent: ((InputEvent) -> Void)?
    /// Only capture while the session window is the one being used.
    var shouldCapture: (() -> Bool)?
    /// Local chords, handled here and never forwarded: leaving fullscreen or
    /// releasing a grab has to work even while every key is being captured.
    var onLocalShortcut: ((UInt16) -> Bool)?

    private var port: CFMachPort?
    private var source: CFRunLoopSource?

    /// Gesture events are not in the public enum, but the window server
    /// produces them and they pass through a tap.
    private static let gestureType = CGEventType(rawValue: 29)!

    private enum Field {
        static let hidType = CGEventField(rawValue: 110)!
        static let zoomValue = CGEventField(rawValue: 113)!
        static let swipeValue = CGEventField(rawValue: 115)!
        static let phase = CGEventField(rawValue: 132)!
    }

    func start() -> Bool {
        guard port == nil else { return true }
        var mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << Self.gestureType.rawValue)

        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: .defaultTap,
                                           eventsOfInterest: CGEventMask(mask),
                                           callback: inputTapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }

        self.port = port
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else { return false }
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        _ = mask
        return true
    }

    func stop() {
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
    }

    fileprivate func handle(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        // The system disables a tap whose callback is slow, and a disabled tap
        // silently stops capturing: capture works in one session and never
        // again. It has to be asked to resume.
        if event.type == .tapDisabledByTimeout || event.type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        guard shouldCapture?() == true else { return Unmanaged.passUnretained(event) }

        if event.type == Self.gestureType {
            guard let input = gestureEvent(from: event) else { return Unmanaged.passUnretained(event) }
            InputLog.capture(input)
            onEvent?(input)
            return nil
        }

        if event.type == .keyDown {
            let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let wantsControl = event.flags.contains(.maskControl) && event.flags.contains(.maskAlternate)
            if wantsControl, onLocalShortcut?(code) == true { return nil }
        }

        guard let input = keyEvent(from: event) else { return Unmanaged.passUnretained(event) }
        InputLog.capture(input)
        onEvent?(input)
        return nil
    }

    private func keyEvent(from event: CGEvent) -> InputEvent? {
        let kind: InputEvent.Kind
        switch event.type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        default: return nil
        }
        var out = InputEvent(kind: kind)
        out.code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        out.flags = UInt64(event.flags.rawValue)
        out.isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if kind != .flagsChanged {
            // The character is what carries the layout and any input method the
            // client is running, and it comes from AppKit rather than the tap.
            if let ns = NSEvent(cgEvent: event) {
                out.characters = ns.characters
                out.charactersIgnoringModifiers = ns.charactersIgnoringModifiers
            }
        }
        out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
        return out
    }

    private func gestureEvent(from event: CGEvent) -> InputEvent? {
        let hidType = event.getIntegerValueField(Field.hidType)
        let phase = event.getIntegerValueField(Field.phase)
        switch hidType {
        case 8:  // zoom
            var out = InputEvent(kind: .magnify)
            out.magnification = event.getDoubleValueField(Field.zoomValue)
            out.phase = UInt8(truncatingIfNeeded: phase)
            out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
            return out
        case 16:  // navigation swipe
            guard phase == 1 else { return nil }  // the began step carries direction
            let direction = event.getIntegerValueField(Field.swipeValue)
            var out = InputEvent(kind: .gesture)
            out.dx = direction == 4 ? -1 : (direction == 8 ? 1 : 0)
            out.dy = direction == 1 ? 1 : (direction == 2 ? -1 : 0)
            out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
            return out
        default:
            return nil
        }
    }
}

private let inputTapCallback: CGEventTapCallBack = { _, _, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<InputTap>.fromOpaque(userInfo).takeUnretainedValue()
    return tap.handle(event)
}
