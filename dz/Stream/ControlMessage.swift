//
//  ControlMessage.swift
//  dz
//
//  The control channel is bidirectional: the client sends input, the host
//  sends back what it is actually doing.
//
//  The host broadcasting its real encode rate is what keeps it from encoding
//  frames nobody will look at. The client can see what it is being sent and
//  what the host is spending, and the numbers on both ends agree because they
//  come from the same place.
//

import Foundation

/// What the host reports so both ends agree on what the stream is doing.
struct SessionStats: Codable, Equatable {
    var role: String
    /// Frames actually encoded in the last measurement window.
    var fps: Double
    /// Measured throughput in megabits per second over the same window.
    var mbps: Double = 0
    var framesSent: Int
    var packetsSent: Int
    var bytesSent: Int
    /// Frames the capture delivered that the cadence gate threw away.
    var framesSkipped: Int
    /// The ceiling the user pinned, echoed back so the client can show both.
    var targetFps: Int
    /// The parity being sent right now, which is adaptive, and the floor the
    /// user pinned. A client showing the setting would otherwise claim a number
    /// the stream is not running at.
    var fecOverhead: Double?
    var timestampMicros: UInt64
}

/// A display the host can share. Width and height are the display's pixel
/// dimensions, which are what the client uses to offer resolution scale factors.
struct HostDisplay: Codable, Equatable {
    var id: UInt32
    var name: String
    var width: Int
    var height: Int
    var scale: Double
    var main: Bool
}

/// Everything the client needs to know about the host before it chooses a
/// profile, followed by the settings that actually took effect.
struct HostSessionState: Codable, Equatable {
    var hostName: String
    var displays: [HostDisplay]
    var displayID: UInt32
    var settings: StreamSettings
    var configured: Bool
    var error: String?
    /// Whether the host packs pointer events. Optional so a host that predates
    /// the format still decodes, and a client that sees nil keeps sending JSON.
    var binaryInput: Bool? = nil
}

extension HostSessionState {
    var json: [String: Any] {
        var out: [String: Any] = [
            "hostName": hostName,
            "displayID": Int(displayID),
            "configured": configured,
            "settings": StreamProfile.json(settings),
            "displays": displays.map {
                ["id": Int($0.id), "name": $0.name, "width": $0.width,
                 "height": $0.height, "scale": $0.scale, "main": $0.main] as [String: Any]
            },
        ]
        if let error { out["error"] = error }
        return out
    }
}

/// What the client actually received in the last window.
///
/// The host can only measure what it sent. A frame's worth of parity is only
/// worth paying while the link drops datagrams, and the only place that is
/// visible is the receive side, so it reports once a second and the host
/// adjusts its parity against these counters.
struct LinkReport: Codable, Equatable {
    var received: UInt32
    var recovered: UInt32
    var dropped: UInt32
    var malformed: UInt32
    var resets: UInt32
}

enum ControlMessage: Codable {
    case input(InputEvent)
    case stats(SessionStats)
    case clipboard(ClipboardPayload)
    case configure(StreamSettings)
    /// The client could not decode and needs a fresh reference point.
    case requestKeyframe
    /// One Opus frame of the host's system audio.
    case audio(Data)
    /// The client's received counters, once a second.
    case link(LinkReport)
    /// The client, or the user at the menubar, choosing which display is shared.
    case display(UInt32)
    case hostState(HostSessionState)

    private enum CodingKeys: String, CodingKey { case kind, input, stats, clipboard, configure, hostState, requestKeyframe, audio, link, display }
    private enum Kind: String, Codable { case input, stats, clipboard, configure, hostState, requestKeyframe, audio, link, display }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .input: self = .input(try container.decode(InputEvent.self, forKey: .input))
        case .stats: self = .stats(try container.decode(SessionStats.self, forKey: .stats))
        case .clipboard: self = .clipboard(try container.decode(ClipboardPayload.self, forKey: .clipboard))
        case .configure: self = .configure(try container.decode(StreamSettings.self, forKey: .configure))
        case .hostState: self = .hostState(try container.decode(HostSessionState.self, forKey: .hostState))
        case .requestKeyframe: self = .requestKeyframe
        case .audio: self = .audio(try container.decode(Data.self, forKey: .audio))
        case .link: self = .link(try container.decode(LinkReport.self, forKey: .link))
        case .display: self = .display(try container.decode(UInt32.self, forKey: .display))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .input(let event):
            try container.encode(Kind.input, forKey: .kind)
            try container.encode(event, forKey: .input)
        case .stats(let stats):
            try container.encode(Kind.stats, forKey: .kind)
            try container.encode(stats, forKey: .stats)
        case .clipboard(let payload):
            try container.encode(Kind.clipboard, forKey: .kind)
            try container.encode(payload, forKey: .clipboard)
        case .configure(let settings):
            try container.encode(Kind.configure, forKey: .kind)
            try container.encode(settings, forKey: .configure)
        case .hostState(let state):
            try container.encode(Kind.hostState, forKey: .kind)
            try container.encode(state, forKey: .hostState)
        case .requestKeyframe:
            try container.encode(Kind.requestKeyframe, forKey: .kind)
        case .audio(let packet):
            try container.encode(Kind.audio, forKey: .kind)
            try container.encode(packet, forKey: .audio)
        case .link(let report):
            try container.encode(Kind.link, forKey: .kind)
            try container.encode(report, forKey: .link)
        case .display(let id):
            try container.encode(Kind.display, forKey: .kind)
            try container.encode(id, forKey: .display)
        }
    }
}

/// Length-prefixed framing for the control stream.
enum ControlFraming {
    /// Largest message accepted on the control channel.
    ///
    /// This has to cover a clipboard image. At one megabyte it did not, so
    /// copying a screenshot made the peer treat a legitimate frame as
    /// corruption and drop the whole session.
    static let maxFrameBytes = 24 * 1024 * 1024

    /// A packed pointer event, framed like every other message.
    ///
    /// The body starts with a byte JSON never does, so a peer that does not
    /// know the format skips the message instead of dropping the session.
    static func encode(input event: InputEvent) -> Data {
        var body = Data(capacity: InputEvent.packedSize)
        body.append(InputEvent.packedMagic)
        body.append(contentsOf: event.packed)
        var out = Data(capacity: 4 + body.count)
        let length = UInt32(body.count)
        out.append(UInt8(truncatingIfNeeded: length >> 24))
        out.append(UInt8(truncatingIfNeeded: length >> 16))
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
        out.append(body)
        return out
    }

    static func encode(_ message: ControlMessage) -> Data? {
        guard let body = try? JSONEncoder().encode(message) else { return nil }
        var out = Data(capacity: 4 + body.count)
        let length = UInt32(body.count)
        out.append(UInt8(truncatingIfNeeded: length >> 24))
        out.append(UInt8(truncatingIfNeeded: length >> 16))
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
        out.append(body)
        return out
    }

    /// Pulls complete messages out of the buffer.
    ///
    /// A length that cannot be right means the stream is no longer the stream we
    /// are reading, so it is reported rather than skipped: walking on and
    /// hoping would take an unbounded amount of memory and never recover.
    static func drain(_ buffer: inout Data, corrupted: inout Bool) -> [ControlMessage] {
        var messages: [ControlMessage] = []
        while buffer.count >= 4 {
            let head = [UInt8](buffer.prefix(4))
            let length = Int(UInt32(head[0]) << 24 | UInt32(head[1]) << 16 | UInt32(head[2]) << 8 | UInt32(head[3]))
            guard length > 0, length <= ControlFraming.maxFrameBytes else {
                corrupted = true
                buffer.removeAll()
                return messages
            }
            guard buffer.count >= 4 + length else { break }
            // Data indices are not zero-based once anything has been removed,
            // so the slice has to be expressed from startIndex.
            let start = buffer.startIndex
            let body = buffer.subdata(in: (start + 4)..<(start + 4 + length))
            buffer.removeFirst(4 + length)
            if body.first == InputEvent.packedMagic {
                if let event = InputEvent.unpack([UInt8](body.dropFirst())[...]) { messages.append(.input(event)) }
                continue
            }
            if let message = try? JSONDecoder().decode(ControlMessage.self, from: body) {
                messages.append(message)
            }
        }
        return messages
    }
}
