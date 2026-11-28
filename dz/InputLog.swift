//
//  InputLog.swift
//  dz
//
//  Event tracing for the input path, off unless asked for.
//
//  A gesture that does nothing looks identical whether it was never captured,
//  never sent, or rejected on arrival, and there is no way to tell from the
//  outside. Setting DZ_INPUT_LOG=1 prints every event as it is captured and as
//  it is posted, so one session answers the question.
//

import Foundation

enum InputLog {
    static let enabled = ProcessInfo.processInfo.environment["DZ_INPUT_LOG"] != nil

    static func capture(_ event: InputEvent) { write("capture", event) }
    static func post(_ event: InputEvent) { write("post", event) }

    private static func write(_ side: String, _ event: InputEvent) {
        guard enabled else { return }
        var parts = [side, event.kind.rawValue, "code=" + String(event.code),
                     "flags=" + String(format: "0x%llx", event.flags)]
        if event.phase != 0 { parts.append("phase=" + String(event.phase)) }
        if event.momentumPhase != 0 { parts.append("momentum=" + String(event.momentumPhase)) }
        if event.magnification != 0 {
            parts.append("mag=" + String(format: "%.4f", event.magnification))
        }
        if event.dx != 0 || event.dy != 0 {
            parts.append("d=" + String(format: "%.1f,%.1f", event.dx, event.dy))
        }
        FileHandle.standardError.write(Data((parts.joined(separator: " ") + "\n").utf8))
    }
}
