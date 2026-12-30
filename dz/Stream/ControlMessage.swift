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
    /// The bitrate the encoder is configured with right now, which is not the
    /// profile's number when the link has pulled it down.
    var targetBitrate: Int?
    var timestampMicros: UInt64
    /// Per-stage host latency in milliseconds for the last stats window.
    /// Optional so peers from before this instrumentation still decode stats;
    /// nil means the host did not measure (or sent no frames in that window).
    var captureToEncodeMs: Double? = nil
    var convertMs: Double? = nil
    var encodeMs: Double? = nil
    var pacerWaitMs: Double? = nil
    var sendMs: Double? = nil
    var hostLatencyMs: Double? = nil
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
    /// The display's refresh rate, when CoreGraphics reports one. The client
    /// uses it with its own panel's rate to cap the frame-rate control.
    var refreshRate: Int? = nil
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
    /// Whether the host echoes a round-trip probe. Optional for the same reason
    /// binaryInput is: a host from before this existed does not, and a client
    /// that sees nil never asks - which is what keeps a new client on an old
    /// host from spending a message per second on nothing.
    var rtt: Bool? = nil
    /// Whether the host is sending audio on the client's own audio socket
    /// instead of down the control stream - and whether that socket is
    /// delivering, since a host that could only report the offer left a
    /// filtered port saying the fast path was on for the whole session while
    /// nothing arrived. Optional for the same reason: a host that predates the
    /// audio path has no such field, and the client keeps reading audio off the
    /// control stream, which every version understands.
    var audioUDP: Bool? = nil
    /// Whether the host is reading and writing the clipboard on the client's own
    /// connection instead of down the control stream.
    ///
    /// The same shape as audioUDP: the client offered a port, the host opened
    /// it, and this is the host reporting what is happening, so a reader can
    /// tell a session on the second connection from one still on the control
    /// stream. It is read from the connection itself rather than remembered
    /// from the moment it opened, so a connection that dies stops saying it is
    /// there.
    /// A client does not need it to choose a stream - a peer on its own socket is
    /// that answer, and it cannot be stale - and a host from before this path has
    /// no such field, which reads as nil and changes nothing at either end.
    var clipboardStream: Bool? = nil
    /// Whether the host reads a clipboard payload packed rather than as base64
    /// inside a Codable message - and so whether the client should send its own
    /// copies packed.
    ///
    /// Optional in the shape binaryInput and audioUDP are optional: a host from
    /// before the packed form has no such field, so a client that sees nil keeps
    /// writing the JSON form, which every version decodes. The two directions
    /// have a field each because each side says what it can READ, which is the
    /// only thing the other side needs to know before it writes.
    var binaryClipboard: Bool? = nil
}

/// One round trip on the control channel, timed against one clock.
///
/// The client writes its own monotonic clock into the ping and the host echoes
/// it unchanged, so the answer is measured against a single origin. This exists
/// because the alternative - subtracting the host's uptime stamp from the
/// client's own clock, which is what the video path did - compares two
/// unrelated origins and produces the difference between two machines' boot
/// times with a transfer time lost somewhere inside it.
///
/// A new message kind rather than a field on an existing one: an older peer
/// cannot decode the kind and drops the message it cannot read, which is how
/// every other addition here stayed compatible with a peer that predates it.
struct RttProbe: Codable, Equatable {
    /// Correlates the echo with the request, for the log.
    var seq: UInt32
    /// The client's monotonic clock in microseconds, when it wrote the ping.
    var clientMicros: UInt64
}

/// What the round trip has been doing, smoothed.
///
/// An eighth of each new sample, which is what ENet does to the estimate on its
/// own control channel: at a few pings a second it converges in about two
/// seconds, and one spike moves the answer by an eighth of itself instead of all
/// of it. The recent samples are kept so the panel and the probe can report a
/// distribution rather than a single number - a median that agrees with the
/// smoothed value is what makes the smoothed value credible.
struct RttEstimator: Equatable {
    /// Smoothed round trip in milliseconds, or -1 before the first sample.
    private(set) var smoothedMs: Double = -1
    private(set) var samples = 0
    private(set) var recent: [Double] = []

    /// Samples kept for min/median/max.
    static let memory = 32
    private static let weight = 0.125
    /// Anything outside this is not a round trip: a negative age is two clocks
    /// disagreeing, and ten seconds is a stalled connection rather than a link.
    private static let ceilingMs: Double = 5_000

    mutating func record(_ milliseconds: Double) {
        guard milliseconds >= 0, milliseconds < Self.ceilingMs else { return }
        smoothedMs = smoothedMs < 0
            ? milliseconds
            : smoothedMs * (1 - Self.weight) + milliseconds * Self.weight
        samples += 1
        recent.append(milliseconds)
        if recent.count > Self.memory { recent.removeFirst(recent.count - Self.memory) }
    }

    /// The last measurement, or zero before there is one.
    var currentMs: Double { smoothedMs < 0 ? 0 : smoothedMs }
    var hasSample: Bool { smoothedMs >= 0 }
    var minMs: Double { recent.min() ?? 0 }
    var maxMs: Double { recent.max() ?? 0 }
    var medianMs: Double {
        guard !recent.isEmpty else { return 0 }
        return recent.sorted()[recent.count / 2]
    }
    /// Average change between consecutive samples: a stable high-latency link
    /// has a large round trip and near-zero jitter, while a jittery path varies
    /// sample to sample. This is what the reassembler needs to decide how long
    /// a missing frame may still be in flight, without treating a stable slow
    /// link as lossy or a fast jittery one as local. Only the most recent
    /// samples are used so a path change is reflected within a few seconds
    /// instead of waiting for the full min/median/max history to turn over.
    var jitterMs: Double {
        let values = Array(recent.suffix(8))
        guard values.count > 1 else { return 0 }
        var total = 0.0
        for index in 1..<values.count {
            total += abs(values[index] - values[index - 1])
        }
        return total / Double(values.count - 1)
    }
}

extension HostSessionState {
    var json: [String: Any] {
        var out: [String: Any] = [
            "hostName": hostName,
            "displayID": Int(displayID),
            "configured": configured,
            "settings": StreamProfile.json(settings),
            "displays": displays.map {
                var d: [String: Any] = ["id": Int($0.id), "name": $0.name, "width": $0.width,
                                        "height": $0.height, "scale": $0.scale, "main": $0.main]
                if let refresh = $0.refreshRate { d["refreshRate"] = refresh }
                return d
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
    /// Fragments the link lost in this window, counted once each.
    ///
    /// This is the cause, and it is what parity is sized from: the frames the
    /// client had to give up on are the damage, but they are rare by design
    /// and a controller reacting to them alone has one bit of information.
    /// Optional because a client from before this existed does not send it,
    /// and a host that cannot read the number falls back to the profile.
    var erased: UInt32? = nil
    /// Unique data fragments that actually arrived in the window. Older peers
    /// omit it; the host then falls back to received, which includes parity.
    var dataReceived: UInt32? = nil
    /// Frames handed to the decoder in the same window, so the host can weigh
    /// the frames it lost against the frames that arrived.
    var released: UInt32? = nil
    /// Datagrams the client's audio socket received in this window.
    ///
    /// This is the audio path's only proof of life. The host can see what it
    /// sent to that socket and nothing else: a filtered port accepts every
    /// datagram, so a socket that is open and a socket that is delivering look
    /// identical from there. The client is the one end that can see an arrival,
    /// so it reports the count and the host falls back to the control stream
    /// when audio goes out and this stays at zero.
    var audio: UInt32? = nil
    /// Frames the playout buffer rebuilt from parity in this window.
    var audioRecovered: UInt32? = nil
    /// Frames it gave up on in this window: the number that says what the path
    /// sounds like rather than what it carried.
    var audioUnderruns: UInt32? = nil
    /// Frames that arrived after they had been given up on.
    var audioLate: UInt32? = nil
    /// Frames the client decoded but replaced before presenting, and frames
    /// the display actually presented, in this window. The host uses these to
    /// tell a client-side presentation bottleneck from a link problem.
    var coalesced: UInt32? = nil
    var presented: UInt32? = nil
    /// Frames the client gated because their reference chain was already
    /// broken. They are client-side recovery, not link loss, and must not be
    /// charged to the congestion controller as lost frames.
    var gated: UInt32? = nil
}

/// What the client can read, said once so the host does not have to guess.
///
/// Both ends are this app, so in practice both speak everything. The flag is
/// what keeps an older peer working: a host that is not told sends the JSON
/// form, which every version understands.
struct ClientCapabilities: Codable, Equatable {
    /// The client reads an audio frame as a length-prefixed binary message
    /// rather than base64 inside JSON.
    var binaryAudio: Bool = true
    /// The client reads a clipboard payload packed - magic, flags, stamp and the
    /// image as itself - rather than base64 inside JSON, and the host may write
    /// that form to it.
    ///
    /// Offered by every build that can decode it, unconditionally: unlike the
    /// audio socket and the clipboard port below, this is a decoder rather than
    /// something that can fail to bind. Optional so a client from before the
    /// packed form reads as nil, which leaves the host writing JSON to it, and
    /// so a host from before it ignores the key as it ignores any it does not
    /// know.
    var binaryClipboard: Bool? = nil
    /// The client's own audio socket, when it has one, so the host can send
    /// audio there instead of down the control stream.
    ///
    /// Optional, and absent is how this degrades: a client from before the audio
    /// path says nothing, so the host keeps its audio on the control stream; a
    /// host from before it does not read the key at all, so a new client ends up
    /// in exactly the same place - audio off the control stream, which every
    /// version understands. Nothing is assumed from the mere fact that both ends
    /// are this app.
    var audioPort: UInt16? = nil
    /// The client's own port for the clipboard, when it bound one.
    ///
    /// The second connection a capability has opened, and for the same reason:
    /// an 8 MB screenshot on the control stream is a second of wire that the
    /// pointer and the keyframe request queue behind. A client from before this
    /// offers no port and gets the clipboard on the control stream, which every
    /// version understands; a client whose port would not bind offers nothing,
    /// which comes to the same thing.
    var clipboardPort: UInt16? = nil
    /// The refresh rate of the display the client window is on. The host caps
    /// its capture cadence to this so a 75 Hz host does not send 75 fps to a
    /// 60 Hz client. Optional: an older client sends nothing and keeps the
    /// profile's frame rate.
    var displayRefreshRate: Int? = nil
}

extension ClientCapabilities {
    /// Whether this client reads the clipboard packed. Absent from a client from
    /// before the packed form, and absent reads as no: the JSON form is what
    /// every version decodes, so it is the one a peer that said nothing gets.
    var readsPackedClipboard: Bool { binaryClipboard == true }
}

extension HostSessionState {
    /// The same reading on the other side: whether this host reads the clipboard
    /// packed, and so whether the client's own copies go out packed.
    var readsPackedClipboard: Bool { binaryClipboard == true }
}

/// A native desktop action the client asks the host to perform. These are
/// host-side system actions, not key events: the host invokes its own Spaces
/// and Mission Control directly.
enum HostAction: String, Codable {
    case missionControl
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
    /// What the client can read. Sent once, before anything else.
    case capabilities(ClientCapabilities)
    case hostState(HostSessionState)
    /// The client asking how long a round trip takes, carrying its own clock.
    case ping(RttProbe)
    /// The host returning that stamp untouched.
    case pong(RttProbe)
    /// The client entering or leaving locked pointer mode. The host shows its
    /// own cursor in the stream while locked and hides it while free so the
    /// client's local cursor is the only pointer in ordinary desktop use.
    case pointerCapture(Bool)
    /// The client asking the host to perform a native desktop action.
    case hostAction(HostAction)

    private enum CodingKeys: String, CodingKey { case kind, input, stats, clipboard, configure, hostState, requestKeyframe, audio, link, display, capabilities, ping, pong, pointerCapture, hostAction }
    private enum Kind: String, Codable { case input, stats, clipboard, configure, hostState, requestKeyframe, audio, link, display, capabilities, ping, pong, pointerCapture, hostAction }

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
        case .capabilities: self = .capabilities(try container.decode(ClientCapabilities.self, forKey: .capabilities))
        case .ping: self = .ping(try container.decode(RttProbe.self, forKey: .ping))
        case .pong: self = .pong(try container.decode(RttProbe.self, forKey: .pong))
        case .pointerCapture: self = .pointerCapture(try container.decode(Bool.self, forKey: .pointerCapture))
        case .hostAction: self = .hostAction(try container.decode(HostAction.self, forKey: .hostAction))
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
        case .capabilities(let caps):
            try container.encode(Kind.capabilities, forKey: .kind)
            try container.encode(caps, forKey: .capabilities)
        case .ping(let probe):
            try container.encode(Kind.ping, forKey: .kind)
            try container.encode(probe, forKey: .ping)
        case .pong(let probe):
            try container.encode(Kind.pong, forKey: .kind)
            try container.encode(probe, forKey: .pong)
        case .pointerCapture(let locked):
            try container.encode(Kind.pointerCapture, forKey: .kind)
            try container.encode(locked, forKey: .pointerCapture)
        case .hostAction(let action):
            try container.encode(Kind.hostAction, forKey: .kind)
            try container.encode(action, forKey: .hostAction)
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

    /// Marks a frame as one packed Opus packet. JSON never starts with it.
    ///
    /// The same bytes carried as JSON are base64: a third longer, wrapped in a
    /// key, at fifty messages a second on both ends. Audio is the smallest part
    /// of the stream, so this is not where the bandwidth is, but it is where
    /// two JSON encode/parse pairs per frame were, and it is the difference
    /// between 96 kbps of audio costing 96 kbps and costing 140.
    static let audioMagic: UInt8 = 0xB2

    static func encode(audio packet: Data) -> Data {
        var out = Data(capacity: 5 + packet.count)
        let length = UInt32(packet.count + 1)
        out.append(UInt8(truncatingIfNeeded: length >> 24))
        out.append(UInt8(truncatingIfNeeded: length >> 16))
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
        out.append(audioMagic)
        out.append(packet)
        return out
    }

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

    /// One clipboard payload, packed or in the JSON form an older peer reads.
    ///
    /// The JSON form is what every version understands and is what an unpacked
    /// call here writes; the packed one exists because base64 inside a Codable
    /// message paid a third over the wire for an encoding that only made sense
    /// while the clipboard shared a stream with input. Which one goes out is the
    /// caller's decision, taken from what the peer said it can read, so this is
    /// a choice of alphabet rather than a message the peer has to decode.
    static func encode(clipboard payload: ClipboardPayload, packed: Bool) -> Data? {
        guard packed else { return encode(.clipboard(payload)) }
        let body = payload.packed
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

    /// Pulls complete frame bodies out of the buffer without decoding them,
    /// so a large JSON clipboard body is decoded outside the channel lock.
    ///
    /// A length that cannot be right means the stream is no longer the stream we
    /// are reading, so it is reported rather than skipped: walking on and
    /// hoping would take an unbounded amount of memory and never recover.
    static func takeFrames(_ buffer: inout Data, corrupted: inout Bool) -> [Data] {
        var frames: [Data] = []
        while buffer.count >= 4 {
            let head = [UInt8](buffer.prefix(4))
            let length = Int(UInt32(head[0]) << 24 | UInt32(head[1]) << 16 | UInt32(head[2]) << 8 | UInt32(head[3]))
            guard length > 0, length <= ControlFraming.maxFrameBytes else {
                corrupted = true
                buffer.removeAll()
                return frames
            }
            guard buffer.count >= 4 + length else { break }
            // Data indices are not zero-based once anything has been removed,
            // so the slice has to be expressed from startIndex.
            let start = buffer.startIndex
            let body = buffer.subdata(in: (start + 4)..<(start + 4 + length))
            buffer.removeFirst(4 + length)
            frames.append(body)
        }
        return frames
    }

    static func decode(_ body: Data) -> ControlMessage? {
        if body.first == InputEvent.packedMagic {
            guard let event = InputEvent.unpack([UInt8](body.dropFirst())[...]) else { return nil }
            return .input(event)
        }
        if body.first == audioMagic {
            return .audio(Data(body.dropFirst()))
        }
        if body.first == ClipboardPayload.packedMagic {
            guard let payload = ClipboardPayload(packed: body) else { return nil }
            return .clipboard(payload)
        }
        return try? JSONDecoder().decode(ControlMessage.self, from: body)
    }

    /// Pulls complete messages out of the buffer. Kept for tests and callers
    /// that already hold the whole frame in memory.
    static func drain(_ buffer: inout Data, corrupted: inout Bool) -> [ControlMessage] {
        takeFrames(&buffer, corrupted: &corrupted).compactMap(decode)
    }
}
