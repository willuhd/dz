//
//  StreamSettings.swift
//  dz
//
//  The knobs a session is pinned to. dz does not adapt on its own: a session
//  runs at the bitrate, frame rate and resolution it was told to run at, and
//  keeps running there. `adaptive` is the one exception, and it is the user's
//  to turn on: the link may then pull the encoder below the cap, never above
//  it, and never touch the cap itself.
//

import Foundation

/// What the encoder is told to do with its bitrate.
enum RateControl: String, Codable, CaseIterable {
    /// Constant bitrate. Needs low delay prediction; the encoder refuses it
    /// for random access streams.
    case cbr
    /// Variable bitrate with a ceiling.
    case vbr
}

/// Everything that defines a stream, in one value that can be diffed, logged
/// and sent to the peer.
struct StreamSettings: Codable, Equatable {
    var width: Int = 1920
    var height: Int = 1080
    var frameRate: Int = 60

    /// Bits per second the encoder is pinned to.
    var bitrate: Int = 6_000_000
    /// Whether the link may scale the encoder below `bitrate`.
    ///
    /// Off is the default and the meaning of the number: the user set it, and
    /// the session runs at it. On, the number is a cap the congestion
    /// controller may pull the encoder under, and never above.
    var adaptive: Bool = false
    /// How much of the shared display's native size to send, 0.1...1.0.
    ///
    /// A pixel count cannot mean the same thing on two displays: 1920x1080 is
    /// full size on a small panel and half of a 5K one, which is why a display
    /// picked from the list used to stream at whatever the profile said rather
    /// than at its own resolution. The size is derived per display.
    var resolutionScale: Double? = 1.0
    /// SVT-AV1 preset, `presetRange`: 0 is the slowest and the best, 10 the
    /// fastest this build implements.
    var preset: Int = 10

    /// The presets this build of SVT-AV1 implements, 0...10.
    ///
    /// The library's own `EncMode` goes to M13 (EbSvtAv1Enc.h:43-60), but it
    /// maps anything above M10 down to M10 unless `rtc` is set
    /// (enc_handle.c:4266-4276), and dz never sets it. It says so only on
    /// stderr - `Svt[warn]: Preset M13 is mapped to M10.` - so the settings
    /// offered 0...13 and three of the presets a person could pick quietly
    /// encoded at M10. An encode benchmark across 10, 11, 12 and 13 measured
    /// one encoder four times: 7,134 kbps at every one of them, to the byte
    /// (.agents/tmp/k2 §6). A setting a user can choose has to be the setting
    /// that runs, so the range stops where the library stops.
    ///
    /// Read off the library's own enum rather than written as 10, so a build
    /// that implements more presets moves the range with it. `--selftest`
    /// states 0...10 as a literal and turns red if this moves, because a wider
    /// range is then a decision to take, not a silent widening.
    static let presetRange: ClosedRange<Int> = 0...Int(ENC_M10.rawValue)
    var rateControl: RateControl = .cbr

    /// Starting fraction of the stream spent on parity, 0...1. The session
    /// prices it from measured link loss around this profile value.
    var fecOverhead: Double = 0.1
    /// Frames the client may buffer before it starts dropping. Higher absorbs
    /// jitter at the cost of input latency.
    var jitterFrames: Int = 3
    /// Datagram size for the video path. Smaller fits links with a low
    /// MTU, where a larger packet is fragmented and lost in transit.
    var packetSize: Int = 1_200
    /// Opus bitrate in kilobits per second. Independent of the video budget.
    var audioKbps: Int = 96

    /// The even pixel size of a display at a resolution scale, shared by the
    /// host's encoder sizing and the client's initial window sizing.
    static func scaledSize(displayWidth: Int, displayHeight: Int, resolutionScale: Double?) -> (width: Int, height: Int) {
        let scale = max(0.1, min(1.0, resolutionScale ?? 1.0))
        var width = max(16, Int((Double(displayWidth) * scale).rounded(.down)))
        var height = max(16, Int((Double(displayHeight) * scale).rounded(.down)))
        width -= width % 2
        height -= height % 2
        return (width, height)
    }

    /// Sanity clamp so a bad config fails here rather than inside the encoder.
    func validated() throws -> StreamSettings {
        // Copied, not reconstructed: `adaptive` is the user's answer about the
        // number rather than a number itself, so there is nothing here to clamp.
        var s = self
        s.width = max(16, min(width, 7_680))
        s.height = max(16, min(height, 4_320))
        s.frameRate = max(1, min(frameRate, 240))
        s.bitrate = max(16_000, min(bitrate, 200_000_000))
        if let scale = resolutionScale { s.resolutionScale = max(0.1, min(1.0, scale)) }
        // Clamped, not refused, like every other field here: a profile saved
        // while the range ran to 13 carries a preset this build does not have,
        // and the answer is the nearest one it does - an error would throw away
        // the rest of the profile with it.
        s.preset = max(Self.presetRange.lowerBound, min(preset, Self.presetRange.upperBound))
        s.fecOverhead = max(0, min(fecOverhead, 1))
        s.jitterFrames = max(1, min(jitterFrames, 30))
        // 0 is off: nothing is captured, encoded or sent.
        s.audioKbps = max(0, min(audioKbps, 512))
        s.packetSize = max(576, min(packetSize, 1_400))
        // AV1 encodes 4:2:0, so both axes must be even.
        s.width -= s.width % 2
        s.height -= s.height % 2
        return s
    }

    /// What the encoder is pinned to, as a stable summary for logs and the UI.
    var summary: String {
        let mbps = String(format: "%.1f", Double(bitrate) / 1_000_000)
        let rate = adaptive ? "\(mbps) Mbps cap" : "\(mbps) Mbps"
        return "\(width)x\(height)@\(frameRate) \(rate) AV1 preset \(preset) \(rateControl.rawValue.uppercased()) FEC \(Int(fecOverhead * 100))% buffer \(jitterFrames)f"
    }
}

extension StreamSettings {
    private enum CodingKeys: String, CodingKey {
        case width, height, frameRate, bitrate, adaptive, resolutionScale, preset,
             rateControl, fecOverhead, jitterFrames, packetSize, audioKbps
    }

    /// Decoded field by field, so a field that did not exist yet falls back to
    /// its default instead of throwing the whole value away.
    ///
    /// This is not only the saved profile: the configure message and the host's
    /// reported state both carry a StreamSettings, and both ends of a session
    /// are two Macs that a person updates one at a time. Adding `adaptive` to a
    /// strict decoder would have made every older peer's message unreadable -
    /// and silently reset the profile the user had pinned.
    ///
    /// Written here rather than in the struct because a member in the struct's
    /// own body would suppress the default initializer every other file uses.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = StreamSettings()
        width = try container.decodeIfPresent(Int.self, forKey: .width) ?? fallback.width
        height = try container.decodeIfPresent(Int.self, forKey: .height) ?? fallback.height
        frameRate = try container.decodeIfPresent(Int.self, forKey: .frameRate) ?? fallback.frameRate
        bitrate = try container.decodeIfPresent(Int.self, forKey: .bitrate) ?? fallback.bitrate
        // A profile from before this existed was pinned: the number was the
        // whole setting then, and nothing has asked it to move since.
        adaptive = try container.decodeIfPresent(Bool.self, forKey: .adaptive) ?? fallback.adaptive
        resolutionScale = try container.decodeIfPresent(Double.self, forKey: .resolutionScale)
            ?? fallback.resolutionScale
        preset = try container.decodeIfPresent(Int.self, forKey: .preset) ?? fallback.preset
        rateControl = try container.decodeIfPresent(RateControl.self, forKey: .rateControl)
            ?? fallback.rateControl
        fecOverhead = try container.decodeIfPresent(Double.self, forKey: .fecOverhead) ?? fallback.fecOverhead
        jitterFrames = try container.decodeIfPresent(Int.self, forKey: .jitterFrames) ?? fallback.jitterFrames
        packetSize = try container.decodeIfPresent(Int.self, forKey: .packetSize) ?? fallback.packetSize
        audioKbps = try container.decodeIfPresent(Int.self, forKey: .audioKbps) ?? fallback.audioKbps
    }
}
