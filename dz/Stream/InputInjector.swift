//
//  InputInjector.swift
//  dz
//
//  Replays the client's keyboard, pointer and trackpad on this Mac.
//
//  Nothing here interprets intent. A key arrives as a keycode with its
//  modifier flags and is pressed as that keycode, so the host's own layout and
//  the host's own applications react exactly as they would to the keyboard
//  plugged into it. There is no translation to text and no per-application
//  behaviour: an application that reads keycodes gets keycodes, and one that
//  reads characters gets characters, because that is what a real keyboard
//  produces.
//

import Foundation
import CoreGraphics
import AppKit

final class InputInjector {
    /// Events posted from a null source are not treated as hardware by the
    /// system hotkey machinery, so Command-Space and the Fn modifier did
    /// nothing on the host. A HID system source is what makes a synthetic
    /// event indistinguishable from the keyboard's own.
    private let source = CGEventSource(stateID: .hidSystemState)
    private let stateLock = NSLock()

    /// Click state has to be carried on the event, or every click is a single
    /// click: a double click is the same down and up with a count of two.
    private var clickCount = 1
    private var lastClickTime = Date.distantPast
    private var lastClickPoint = CGPoint.zero
    /// Buttons currently down, so a drag posts the right dragged event type.
    private var heldButtons: Set<UInt32> = []
    /// Where the left button went down, and whether the pointer has moved far
    /// enough to be a drag. A click with a pixel of jitter must stay a click:
    /// WebKit only clears a selection on mouse-up when the pointer did not move.
    private var mouseDownLocation: CGPoint?
    private var dragExceeded = false
    private var heldKeys: Set<UInt16> = []
    private var modifiersHeld = false
    /// Fractional relative motion carried between events; macOS delta fields
    /// are integers, so dropping the remainder loses slow movement.
    private var fractionalDX: Double = 0
    private var fractionalDY: Double = 0
    private var fractionalScrollX: Double = 0
    private var fractionalScrollY: Double = 0

    /// Coordinates arrive normalised to the session area, 0...1.
    private var screenBounds: CGRect

    init(screenBounds: CGRect = CGDisplayBounds(CGMainDisplayID())) {
        self.screenBounds = screenBounds
    }

    func updateScreenBounds(_ bounds: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        screenBounds = bounds
    }

    private func point(_ x: Double, _ y: Double) -> CGPoint {
        clamped(CGPoint(x: screenBounds.minX + x * screenBounds.width,
                        y: screenBounds.minY + y * screenBounds.height))
    }

    /// Keep a synthetic event inside the display. The window server accepts
    /// off-screen locations, but the cursor would leave the visible screen and
    /// later clicks would land outside it.
    private func clamped(_ point: CGPoint) -> CGPoint {
        let maxX = max(screenBounds.minX, screenBounds.maxX - 1)
        let maxY = max(screenBounds.minY, screenBounds.maxY - 1)
        return CGPoint(x: min(max(point.x, screenBounds.minX), maxX),
                       y: min(max(point.y, screenBounds.minY), maxY))
    }

    /// Wire JSON can carry any finite Double (1e300 was enough). Converting
    /// those straight to Int32 for the scroll wheel or Int64 for mouse deltas
    /// traps and terminates the process. Clamp at the boundary: coordinates to
    /// a generous superset of the normalised range, deltas to a magnitude that
    /// fits both CGEvent fields and Int32 scroll units, magnification to a
    /// value that cannot overflow its fixed-point encoding. Non-finite input
    /// becomes zero rather than a trap. The packed wire form was already
    /// bounded; this closes the JSON fallback for old peers and hand-written
    /// frames.
    static func sanitised(_ event: InputEvent) -> InputEvent {
        func bounded(_ value: Double, _ limit: Double) -> Double {
            guard value.isFinite else { return 0 }
            return min(max(value, -limit), limit)
        }
        var clean = event
        clean.x = bounded(event.x, 1_000)
        clean.y = bounded(event.y, 1_000)
        // Int32 scroll units top out at 2.147e9; 1e9 leaves margin.
        clean.dx = bounded(event.dx, 1_000_000_000)
        clean.dy = bounded(event.dy, 1_000_000_000)
        clean.magnification = bounded(event.magnification, 1_000)
        return clean
    }

    // MARK: - dispatch

    func inject(_ event: InputEvent) {
        stateLock.lock(); defer { stateLock.unlock() }
        let event = Self.sanitised(event)
        switch event.kind {
        case .mouseMove, .mouseDrag:
            injectMotion(event)
        case .mouseDown, .mouseUp:
            let button = button(for: event.code)
            let down = event.kind == .mouseDown
            if down { heldButtons.insert(button.rawValue) } else { heldButtons.remove(button.rawValue) }
            var location = event.pointerConfined ? currentCursorLocation() : point(event.x, event.y)
            if down {
                let now = Date()
                let close = now.timeIntervalSince(lastClickTime) < NSEvent.doubleClickInterval
                let still = hypot(location.x - lastClickPoint.x, location.y - lastClickPoint.y) < 4
                clickCount = (close && still) ? min(clickCount + 1, 3) : 1
                lastClickTime = now
                lastClickPoint = location
                if button == .left {
                    mouseDownLocation = location
                    dragExceeded = event.pointerConfined
                }
            } else if button == .left {
                if !dragExceeded, let downLocation = mouseDownLocation { location = downLocation }
                mouseDownLocation = nil
                dragExceeded = false
            }
            let type: CGEventType
            switch button {
            case .right: type = down ? .rightMouseDown : .rightMouseUp
            case .center: type = down ? .otherMouseDown : .otherMouseUp
            default: type = down ? .leftMouseDown : .leftMouseUp
            }
            post(type: type, at: location, button: button, event: event, clickState: clickCount)
        case .scroll:
            injectScroll(event)
        case .magnify:
            injectMagnify(event)
        case .gesture:
            injectGesture(event)
        case .keyDown, .keyUp, .flagsChanged:
            if event.kind == .keyDown { heldKeys.insert(event.code) }
            if event.kind == .keyUp { heldKeys.remove(event.code) }
            injectKey(event)
        }
    }

    /// Releases anything still held when the peer goes away, so a disconnect
    /// mid-drag or mid-key does not leave the host stuck.
    func reset() {
        stateLock.lock(); defer { stateLock.unlock() }
        let point = currentCursorLocation()
        for raw in heldButtons {
            let button = CGMouseButton(rawValue: raw) ?? .left
            let type: CGEventType
            switch button {
            case .right: type = .rightMouseUp
            case .center: type = .otherMouseUp
            default: type = .leftMouseUp
            }
            if let cg = CGEvent(mouseEventSource: source, mouseType: type,
                                mouseCursorPosition: point, mouseButton: button) {
                tag(cg)
                cg.post(tap: .cghidEventTap)
            }
        }
        for code in heldKeys {
            if let cg = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false) {
                cg.flags = []
                tag(cg)
                cg.post(tap: .cghidEventTap)
            }
        }
        heldButtons.removeAll()
        heldKeys.removeAll()
        if openZoomPhase != .none {
            if let event = GestureInjection.magnify(phase: .cancelled, magnification: 0,
                                                     source: source, tag: tag) {
                event.post(tap: .cghidEventTap)
            }
        }
        openZoomPhase = .none
        if modifiersHeld {
            if let cg = CGEvent(source: source) {
                cg.type = .flagsChanged
                cg.flags = []
                tag(cg)
                cg.post(tap: .cghidEventTap)
            }
            modifiersHeld = false
        }
        clickCount = 1
        lastClickTime = .distantPast
        lastClickPoint = .zero
        mouseDownLocation = nil
        dragExceeded = false
        fractionalDX = 0
        fractionalDY = 0
        fractionalScrollX = 0
        fractionalScrollY = 0
    }

    /// Relative motion moves the host cursor by the integer delta and also
    /// carries that delta on the event. Desktop apps follow the cursor, while
    /// a captured game such as Minecraft reads the delta fields and keeps
    /// turning even when the cursor reaches the edge of the display.
    private func injectMotion(_ event: InputEvent) {
        let relative = event.pointerConfined || event.dx != 0 || event.dy != 0
        if !relative {
            fractionalDX = 0
            fractionalDY = 0
            let location = point(event.x, event.y)
            if event.kind == .mouseDrag, heldButtons.contains(CGMouseButton.left.rawValue), !dragExceeded {
                if let down = mouseDownLocation, hypot(location.x - down.x, location.y - down.y) < 2 { return }
                dragExceeded = true
            }
            let current = currentCursorLocation()
            let dx = Int64((location.x - current.x).rounded())
            let dy = Int64((location.y - current.y).rounded())
            let type: CGEventType = event.kind == .mouseDrag ? dragType(for: event.code) : .mouseMoved
            post(type: type, at: location, button: button(for: event.code), event: event,
                 deltaX: dx, deltaY: dy)
            return
        }
        fractionalDX += event.dx
        fractionalDY += event.dy
        let dx = fractionalDX.rounded(.towardZero)
        let dy = fractionalDY.rounded(.towardZero)
        fractionalDX -= dx
        fractionalDY -= dy
        if event.kind == .mouseMove, dx == 0, dy == 0 { return }
        let current = currentCursorLocation()
        // Keep the host cursor off the screen's extreme edges while locked:
        // reaching the top or bottom reveals the host menubar/Dock over a
        // fullscreen game. Deltas still reach the game at the boundary.
        let inset = min(8, min(screenBounds.width, screenBounds.height) / 4)
        let safe = screenBounds.insetBy(dx: inset, dy: inset)
        let target = CGPoint(x: current.x + dx, y: current.y + dy)
        let location = CGPoint(x: min(max(target.x, safe.minX), max(safe.minX, safe.maxX)),
                               y: min(max(target.y, safe.minY), max(safe.minY, safe.maxY)))
        let type: CGEventType = event.kind == .mouseDrag ? dragType(for: event.code) : .mouseMoved
        post(type: type, at: location, button: button(for: event.code), event: event,
             deltaX: Int64(dx), deltaY: Int64(dy))
    }

    private func currentCursorLocation() -> CGPoint {
        CGEvent(source: source)?.location ?? CGEvent(source: nil)?.location ?? .zero
    }

    private func button(for code: UInt16) -> CGMouseButton {
        CGMouseButton(rawValue: UInt32(code)) ?? .left
    }

    private func dragType(for code: UInt16) -> CGEventType {
        let requested = button(for: code)
        if heldButtons.contains(requested.rawValue) {
            switch requested {
            case .right: return .rightMouseDragged
            case .center: return .otherMouseDragged
            default: return .leftMouseDragged
            }
        }
        if heldButtons.contains(CGMouseButton.left.rawValue) { return .leftMouseDragged }
        if heldButtons.contains(CGMouseButton.right.rawValue) { return .rightMouseDragged }
        if heldButtons.contains(CGMouseButton.center.rawValue) { return .otherMouseDragged }
        return .leftMouseDragged
    }

    private func post(type: CGEventType, at location: CGPoint, button: CGMouseButton,
                      event: InputEvent, clickState: Int = 1,
                      deltaX: Int64 = 0, deltaY: Int64 = 0) {
        guard let cg = CGEvent(mouseEventSource: source, mouseType: type,
                               mouseCursorPosition: location, mouseButton: button) else { return }
        cg.flags = CGEventFlags(rawValue: event.flags)
        if clickState > 1 { cg.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        if deltaX != 0 || deltaY != 0 {
            cg.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
            cg.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        }
        tag(cg)
        cg.post(tap: .cghidEventTap)
    }

    // MARK: - keyboard

    /// The physical key, exactly as pressed. The character the client's layout
    /// produced is not sent: the host's keyboard layout decides what this key
    /// types, which is what "the remote Mac is using this Mac's keyboard"
    /// means.
    private func injectKey(_ event: InputEvent) {
        let flags = CGEventFlags(rawValue: event.flags)
        if event.kind == .flagsChanged {
            postFlagsChanged(event, flags: flags)
            return
        }
        guard let cg = CGEvent(keyboardEventSource: source,
                               virtualKey: CGKeyCode(event.code),
                               keyDown: event.kind == .keyDown) else { return }
        cg.flags = flags
        if event.isRepeat { cg.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        tag(cg)
        cg.post(tap: .cghidEventTap)
    }

    /// A modifier transition is a flagsChanged event carrying the new state.
    /// Posting it as a key press of the modifier's keycode tells the host
    /// nothing, and Fn exists only as a flag bit.
    private func postFlagsChanged(_ event: InputEvent, flags: CGEventFlags) {
        modifiersHeld = flags.rawValue != 0
        guard let cg = CGEvent(source: source) else { return }
        cg.type = .flagsChanged
        cg.setIntegerValueField(.keyboardEventKeycode, value: Int64(event.code))
        cg.flags = flags
        tag(cg)
        cg.post(tap: .cghidEventTap)

        // Fn exists only as a flag, and the window server is selective about
        // honouring it on a synthetic flags event. Posting the key code itself
        // as a press gives applications that watch the key something to see,
        // while the flags event above covers those that watch the modifier.
        if event.code == 63 {
            let down = (flags.rawValue & CGEventFlags.maskSecondaryFn.rawValue) != 0
            if let key = CGEvent(keyboardEventSource: source, virtualKey: 63, keyDown: down) {
                key.flags = flags
                tag(key)
                key.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - trackpad

    /// A trackpad scroll carries a phase and, after the fingers lift, a
    /// momentum phase that the system continues on its own.
    private func injectScroll(_ event: InputEvent) {
        // Trackpad deltas are fractional and the packed wire quantises them to
        // quarter pixels; truncating each event to Int32 loses slow horizontal
        // scrolling entirely. Carry the remainder between events.
        fractionalScrollX += event.dx
        fractionalScrollY += event.dy
        let dx = fractionalScrollX.rounded(.towardZero)
        let dy = fractionalScrollY.rounded(.towardZero)
        fractionalScrollX -= dx
        fractionalScrollY -= dy
        guard let cg = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                               wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { return }
        cg.location = event.pointerConfined ? currentCursorLocation() : point(event.x, event.y)
        cg.flags = CGEventFlags(rawValue: event.flags)
        if event.continuous {
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        }
        if event.phase != 0 {
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(event.phase))
        }
        if event.momentumPhase != 0 {
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(event.momentumPhase))
        }
        tag(cg)
        cg.post(tap: .cghidEventTap)
    }

    /// A pinch is posted as a pinch: a zoom gesture with a phase and a value.
    private var openZoomPhase: GestureInjection.Phase = .none

    private func injectMagnify(_ event: InputEvent) {
        let requested = GestureInjection.Phase(rawValue: event.phase) ?? .changed
        if requested == .changed, openZoomPhase == .none {
            postZoom(phase: .began, magnification: event.magnification)
        }
        if requested == .ended, openZoomPhase == .none { return }
        postZoom(phase: requested, magnification: event.magnification)
        if requested == .ended || requested == .cancelled { openZoomPhase = .none }
    }

    private func postZoom(phase: GestureInjection.Phase, magnification: Double) {
        guard let event = GestureInjection.magnify(phase: phase,
                                                   magnification: magnification,
                                                   source: source,
                                                   tag: tag) else { return }
        if phase == .began { openZoomPhase = .began }
        event.post(tap: .cghidEventTap)
    }

    /// A trackpad swipe becomes a navigation swipe, the gesture the system uses
    /// for Spaces and history.
    private func injectGesture(_ event: InputEvent) {
        guard let direction = GestureInjection.direction(dx: event.dx, dy: event.dy) else { return }
        for posted in GestureInjection.swipe(direction, source: source, tag: tag) {
            posted.post(tap: .cghidEventTap)
        }
    }

    private func tag(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: dzSyntheticEventTag)
    }
}
