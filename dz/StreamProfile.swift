//
//  StreamProfile.swift
//  dz
//
//  The stream settings the user pinned, kept between launches.
//
//  This is the only place a session gets its numbers from, so the UI, the host
//  and the client cannot disagree about what the profile is.
//

import Foundation

enum StreamProfile {
    private static let key = "dz.stream.profile"

    /// The profile to start from, falling back to the default on a fresh launch.
    static func load() -> StreamSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let settings = try? JSONDecoder().decode(StreamSettings.self, from: data) else {
            return defaults
        }
        return settings
    }

    @discardableResult
    static func save(_ settings: StreamSettings) -> StreamSettings {
        let clean = (try? settings.validated()) ?? defaults
        if let data = try? JSONEncoder().encode(clean) {
            UserDefaults.standard.set(data, forKey: key)
        }
        return clean
    }

    /// Chosen for the Intel client on a constrained link. Pinned, never adjusted.
    /// Sixty frames matches the client's 60 Hz panel; a host display that runs
    /// faster should not spend bits on frames the client cannot show.
    static var defaults: StreamSettings {
        var s = StreamSettings()
        s.width = 1920
        s.height = 1080
        s.frameRate = 60
        s.bitrate = 12_000_000
        // Pinned: the number is the user's until they say otherwise.
        s.adaptive = false
        // Half the panel, not native: 1.0 on a 5K display at 8 Mbps was
        // ~0.009 bits/pixel/frame and made software AV1 blur moving text.
        s.resolutionScale = 0.5
        s.preset = 10
        s.rateControl = .cbr
        s.fecOverhead = 0.1
        s.jitterFrames = 3
        return s
    }

    /// What the UI renders into the Settings tab.
    static func json(_ settings: StreamSettings) -> [String: Any] {
        [
            "width": settings.width,
            "height": settings.height,
            "frameRate": settings.frameRate,
            "bitrate": settings.bitrate,
            "adaptive": settings.adaptive,
            "resolutionScale": settings.resolutionScale ?? 1.0,
            "preset": settings.preset,
            "rateControl": settings.rateControl.rawValue,
            "fecOverhead": settings.fecOverhead,
            "jitterFrames": settings.jitterFrames,
            "audioKbps": settings.audioKbps,
            "packetSize": settings.packetSize,
        ]
    }

    /// Applies a dictionary from the UI on top of the current profile.
    static func apply(_ body: [String: Any], to settings: StreamSettings) -> StreamSettings {
        var s = settings
        func int(_ key: String) -> Int? {
            if let v = body[key] as? Int { return v }
            if let v = body[key] as? Double { return Int(exactly: v) }
            if let v = body[key] as? String { return Int(v) }
            return nil
        }
        // A mode, not a number: the panel sends a JSON boolean, and a caller
        // writing 0 or 1 means the same thing.
        func flag(_ key: String) -> Bool? {
            if let v = body[key] as? Bool { return v }
            if let v = body[key] as? Int { return v != 0 }
            return nil
        }
        if let v = int("width") { s.width = v }
        if let v = int("height") { s.height = v }
        if let v = int("frameRate") { s.frameRate = v }
        if let v = int("bitrate") { s.bitrate = v }
        if let v = flag("adaptive") { s.adaptive = v }
        if let v = body["resolutionScale"] as? Double { s.resolutionScale = v }
        if let v = body["resolutionScale"] as? String, let d = Double(v) { s.resolutionScale = d }
        if let v = int("preset") { s.preset = v }
        if let v = int("jitterFrames") { s.jitterFrames = v }
        if let v = int("audioKbps") { s.audioKbps = v }
        if let v = int("packetSize") { s.packetSize = v }
        if let v = body["rateControl"] as? String, let rc = RateControl(rawValue: v) { s.rateControl = rc }
        if let v = body["fecOverhead"] as? Double { s.fecOverhead = v }
        if let v = body["fecOverhead"] as? String, let d = Double(v) { s.fecOverhead = d }
        return s
    }
}
