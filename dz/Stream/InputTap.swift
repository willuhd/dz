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

    private var keyPort: CFMachPort?
    private var keySource: CFRunLoopSource?
    private var gesturePort: CFMachPort?
    private var gestureSource: CFRunLoopSource?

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
        guard keyPort == nil else { return true }
        let keyMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        guard let keyPort = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                              place: .headInsertEventTap,
                                              options: .defaultTap,
                                              eventsOfInterest: CGEventMask(keyMask),
                                              callback: inputTapCallback,
                                              userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        guard let keySource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyPort, 0) else {
            CFMachPortInvalidate(keyPort)
            return false
        }
        self.keyPort = keyPort
        self.keySource = keySource
        CFRunLoopAddSource(CFRunLoopGetMain(), keySource, .commonModes)
        CGEvent.tapEnable(tap: keyPort, enable: true)

        // Gesture events must be observed, never taken. An active tap on
        // gesture events leaves the Touch Bar unresponsive to touch even when
        // the callback returns the event unchanged, because Touch Bar touches
        // travel through the same event type.
        let gestureMask = 1 << Self.gestureType.rawValue
        if let gesturePort = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                               place: .headInsertEventTap,
                                               options: .listenOnly,
                                               eventsOfInterest: CGEventMask(gestureMask),
                                               callback: inputTapCallback,
                                               userInfo: Unmanaged.passUnretained(self).toOpaque()) {
            if let gestureSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gesturePort, 0) {
                self.gesturePort = gesturePort
                self.gestureSource = gestureSource
                CFRunLoopAddSource(CFRunLoopGetMain(), gestureSource, .commonModes)
                CGEvent.tapEnable(tap: gesturePort, enable: true)
            } else {
                CFMachPortInvalidate(gesturePort)
            }
        }
        return true
    }

    func stop() {
        if let keyPort { CGEvent.tapEnable(tap: keyPort, enable: false) }
        if let keySource { CFRunLoopRemoveSource(CFRunLoopGetMain(), keySource, .commonModes) }
        if let keyPort { CFMachPortInvalidate(keyPort) }
        keySource = nil
        keyPort = nil
        if let gesturePort { CGEvent.tapEnable(tap: gesturePort, enable: false) }
        if let gestureSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), gestureSource, .commonModes) }
        if let gesturePort { CFMachPortInvalidate(gesturePort) }
        gestureSource = nil
        gesturePort = nil
    }

    fileprivate func handle(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        // The system disables a tap whose callback is slow, and a disabled tap
        // silently stops capturing: capture works in one session and never
        // again. It has to be asked to resume.
        if event.type == .tapDisabledByTimeout || event.type == .tapDisabledByUserInput {
            if let keyPort { CGEvent.tapEnable(tap: keyPort, enable: true) }
            if let gesturePort { CGEvent.tapEnable(tap: gesturePort, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        guard shouldCapture?() == true else { return Unmanaged.passUnretained(event) }

        if event.type == Self.gestureType {
            // The gesture tap is listen-only, so Touch Bar touches pass
            // through untouched. Forward only trackpad zoom and navigation
            // swipes; everything else is local UI.
            if isTouchBarEvent(event) { return Unmanaged.passUnretained(event) }
            guard isTrackpadGesture(event) else { return Unmanaged.passUnretained(event) }
            if let input = gestureEvent(from: event) {
                onEvent?(input)
            }
            return Unmanaged.passUnretained(event)
        }

        guard let input = keyEvent(from: event) else { return Unmanaged.passUnretained(event) }
        onEvent?(input)
        return nil
    }

    /// Whether a gesture event came from the Touch Bar rather than the
    /// trackpad. Direct touches are the Touch Bar; indirect touches are the
    /// trackpad. The event tap runs on the main run loop, which is where
    /// AppKit requires NSEvent(cgEvent:) to be used.
    private func isTouchBarEvent(_ event: CGEvent) -> Bool {
        guard let nsEvent = NSEvent(cgEvent: event) else { return false }
        if nsEvent.type == .directTouch { return true }
        return nsEvent.allTouches().contains { $0.type == .direct }
    }

    private func isTrackpadGesture(_ event: CGEvent) -> Bool {
        let hidType = event.getIntegerValueField(Field.hidType)
        return hidType == 8 || hidType == 16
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
