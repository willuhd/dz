//
//  InputTap.swift
//  dz
//
//  Captures every key before the local system acts on it, so the host gets
//  the same keys and shortcuts the client's keyboard produced. The tap is
//  key-only: Touch Bar touches are direct-touch events and never enter it.
//

import Cocoa
import CoreGraphics

final class InputTap {
    static let shared = InputTap()

    /// Called for every key event that is being taken off the local system.
    var onEvent: ((InputEvent) -> Void)?
    /// Only capture while the session window is the one being used.
    var shouldCapture: (() -> Bool)?

    private var port: CFMachPort?
    private var source: CFRunLoopSource?

    func start() -> Bool {
        guard port == nil else { return true }
        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: .defaultTap,
                                           eventsOfInterest: CGEventMask(mask),
                                           callback: inputTapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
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
        if event.type == .tapDisabledByTimeout || event.type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard shouldCapture?() == true else { return Unmanaged.passUnretained(event) }
        guard let input = keyEvent(from: event) else { return Unmanaged.passUnretained(event) }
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
        out.flags = event.flags.rawValue
        out.isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        out.timestampMicros = DispatchTime.now().uptimeNanoseconds / 1000
        return out
    }
}

private let inputTapCallback: CGEventTapCallBack = { _, _, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<InputTap>.fromOpaque(userInfo).takeUnretainedValue()
    return tap.handle(event)
}
