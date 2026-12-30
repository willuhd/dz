//
//  Session.swift
//  dz
//
//  The two roles, each binding the pieces into something that runs.
//
//  Host: capture -> convert -> encode -> fragment -> UDP, with input arriving
//  on the control channel and injected locally.
//  Client: UDP -> reassemble -> decode -> draw, with input captured in the view
//  and sent back over the control channel.
//
//  Encoding runs on its own serial queue rather than in the capture callback.
//  The capture queue is shallow on purpose, so letting the encoder block it
//  drops frames, which is the right behaviour when we are behind: fewer, newer
//  frames beat a growing backlog.
//

import Foundation
import AppKit
import Darwin

// MARK: - Host

/// Rolling per-stage host latency, in milliseconds, for the last window.
struct HostLatency {
    var captureToEncodeMs: Double = 0
    var convertMs: Double = 0
    var encodeMs: Double = 0
    var pacerWaitMs: Double = 0
    var sendMs: Double = 0
    var totalMs: Double = 0
    var json: [String: Any] {
        ["captureToEncodeMs": captureToEncodeMs, "convertMs": convertMs,
         "encodeMs": encodeMs, "pacerWaitMs": pacerWaitMs,
         "sendMs": sendMs, "totalMs": totalMs]
    }
}

/// Rolling per-stage client latency, in milliseconds, over recently presented
/// frames. Every field is measured on this Mac's uptime clock.
struct ClientLatency {
    var assemblerMs: Double = 0
    var decodeMs: Double = 0
    var dispatchMs: Double = 0
    var drawMs: Double = 0
    var presentMs: Double = 0
    var glassMs: Double = 0
    var json: [String: Any] {
        ["assemblerMs": assemblerMs, "decodeMs": decodeMs,
         "dispatchMs": dispatchMs, "drawMs": drawMs,
         "presentMs": presentMs, "glassMs": glassMs]
    }
}

/// One frame's host-side stages, keyed by the tag handed to the pacer.
private struct HostFrameTiming {
    let captureAt: UInt64
    let captureToEncodeMs: Double
    let convertMs: Double
    let encodeMs: Double
    let queuedAt: UInt64
}

/// Accumulates host stage averages for one stats window.
private struct HostLatencyWindow {
    private var count = 0
    private var captureToEncode = 0.0
    private var convert = 0.0
    private var encode = 0.0
    private var pacerWait = 0.0
    private var send = 0.0
    private var total = 0.0

    mutating func add(_ timing: HostFrameTiming, firstSentAt: UInt64, finishedAt: UInt64) {
        let pacerWaitMs = firstSentAt > timing.queuedAt
            ? Double(firstSentAt &- timing.queuedAt) / 1000 : 0
        let sendMs = finishedAt > firstSentAt
            ? Double(finishedAt &- firstSentAt) / 1000 : 0
        let totalMs = finishedAt > timing.captureAt
            ? Double(finishedAt &- timing.captureAt) / 1000 : 0
        captureToEncode += timing.captureToEncodeMs
        convert += timing.convertMs
        encode += timing.encodeMs
        pacerWait += pacerWaitMs
        send += sendMs
        total += totalMs
        count += 1
    }

    mutating func take() -> HostLatency? {
        guard count > 0 else { return nil }
        let divisor = Double(count)
        let result = HostLatency(captureToEncodeMs: captureToEncode / divisor,
                                 convertMs: convert / divisor,
                                 encodeMs: encode / divisor,
                                 pacerWaitMs: pacerWait / divisor,
                                 sendMs: send / divisor,
                                 totalMs: total / divisor)
        count = 0; captureToEncode = 0; convert = 0; encode = 0
        pacerWait = 0; send = 0; total = 0
        return result
    }
}

/// A consistent read of the host's counters for the panel.
struct HostCounters {
    var frames = 0
    var packets = 0
    var bytes = 0
    var skipped = 0
    var fps: Double = 0
    var mbps: Double = 0
    var latency = HostLatency()
}

/// A consistent read of the client's counters for the panel.
struct ClientCounters {
    var decoded = 0
    var presented = 0
    var coalesced = 0
    var dropped = 0
    var packets = 0
    var receivedFps: Double = 0
    var presentedFps: Double = 0
    var coalescedFps: Double = 0
    var videoResets = 0
    var latency = ClientLatency()
    var hostStats: SessionStats? = nil
    var hostState: HostSessionState? = nil
}

final class HostSession {
    private let videoPort: UInt16
    private let controlPort: UInt16
    /// The audio path's own port. Video and control keep theirs; audio used to
    /// share the control stream, which is the one thing this file no longer
    /// does for it.
    private let audioPort: UInt16
    /// Read fresh on every use, so a display plugged in while sharing appears
    /// in the picker without the session being restarted.
    private var displays: [HostDisplay] { HostSession.availableDisplays() }
    private var displayID: CGDirectDisplayID

    private var settings: StreamSettings
    private var source: ScreenSource?
    /// Whether the client is in locked pointer mode. Owned by the encode
    /// queue, like the capture source it configures.
    private var pointerLocked = false
    private var encoder: AV1Encoder?
    /// Whether a pipeline is running: capture started and the encoder built.
    ///
    /// It is not "a configuration was accepted". A capture stream that will not
    /// start used to leave this true, so the panel and the client were told the
    /// session was configured while nothing captured - the quiet black screen
    /// this field must never describe again.
    private var configured = false
    private var configurationError: String?
    private var captureGeneration: UInt64 = 0
    /// Consecutive capture failures at the current generation, and the retry
    /// waiting to run, so a display switch or a disconnect can cancel it.
    private var captureFailures = 0
    private var captureRetry: DispatchWorkItem?
    /// Host display reconfiguration: the shared display can change resolution
    /// or aspect while a session is running, and ScreenCaptureKit keeps the
    /// old output size unless the pipeline is rebuilt.
    private var displayObserver: NSObjectProtocol?
    private var displayChangeWork: DispatchWorkItem?
    private static let displayNameLock = NSLock()
    private static var displayNameCache: [CGDirectDisplayID: String] = [:]

    private let converter: I420Converter
    private let injector: InputInjector
    private var sender: VideoSender?
    private let senderLock = NSLock()
    /// The audio socket, opened the first time audio goes out after the client
    /// advertised one. Nil keeps audio on the control stream, which is where a
    /// client that predates the audio path expects to find it.
    private var audioSender: AudioSender?
    /// The port that socket went to, so renegotiating the same answer keeps it.
    private var audioSenderPort: UInt16 = 0
    /// The client's audio port, zero until it advertises one. Behind stateLock
    /// because the control thread writes it and the audio thread reads it.
    private var clientAudioPort: UInt16 = 0
    /// Where the control connection said the peer is, so the audio socket can be
    /// opened when the client's capabilities arrive rather than at connect time.
    private var peerAddress: String?
    /// Blocks frames and adds parity. Packed on audioQueue and reset on a
    /// disconnect from the control queue, so it owns a lock; the reset is also
    /// sent through audioQueue below, because that is the queue the rest of its
    /// state belongs to.
    private var audioBlock = AudioBlockEncoder()
    /// What the audio path has to prove before it is believed: the socket being
    /// open only says the client bound a port.
    private var audioLiveness = AudioLiveness()
    /// The client's running total of audio datagrams, as its report says.
    private var clientAudioTotal = 0
    /// Audio-carrying link reports seen, and the count at the last judge tick,
    /// so a window with no report in it is known rather than assumed quiet.
    private var audioReports = 0
    private var audioReportsAtLastLook = 0
    /// What the sender had sent at the last look, so a window can say whether
    /// audio went out at all.
    private var audioSentAtLastLook = 0
    private var control: ControlChannel?
    private var audioPipe: AudioPipe?
    private var audioSource: AudioSource?
    private let audioQueue = DispatchQueue(label: "dz.audio", qos: .userInteractive)

    private let clipboard = ClipboardSync()
    /// The clipboard's own connection, opened once the client offers a port and
    /// then used both ways. Behind senderLock like the other outgoing sockets;
    /// nil keeps a paste on the control stream, which every version reads.
    private var clipboardSender: ClipboardStream?
    /// The port that connection went to, so renegotiating the same answer keeps
    /// it instead of tearing the socket down and building it again.
    private var clipboardSenderPort: UInt16 = 0
    /// The client's clipboard port, zero until it advertises one.
    private var clientClipboardPort: UInt16 = 0
    /// Whether the client reads the clipboard packed. Behind the same lock as
    /// the port it arrived with, because the clipboard's own queue reads it when
    /// a paste goes out and the control thread writes it when capabilities land.
    private var clientBinaryClipboard = false
    /// The client display's refresh rate, when it advertised one. The capture
    /// cadence is capped to it so a 75 Hz host does not send 75 fps to a 60 Hz
    /// client.
    private var clientDisplayRefreshRate: Int?
    /// Where that connection is opened. Its own queue, never the control
    /// thread: a connect that waits for its deadline must not stop input.
    private let clipboardQueue = DispatchQueue(label: "dz.clipboard.connect", qos: .userInitiated)
    // The encode thread spends milliseconds blocked inside the encoder, so it
    // sits below the interface rather than competing with it.
    private let encodeQueue = DispatchQueue(label: "dz.encode", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "dz.control.accept", qos: .userInteractive)
    private var frameIndex: UInt32 = 0
    private var running = false
    private let stateLock = NSLock()

    private(set) var framesSent = 0
    private(set) var packetsSent = 0
    private(set) var bytesSent = 0
    private(set) var framesSkipped = 0
    /// Why frames were dropped, so the readout can say which it is.
    private var skippedIdentical = 0
    private var skippedBusy = 0
    private var skippedCadence = 0
    var skippedIdenticalCount: Int { stateLock.lock(); defer { stateLock.unlock() }; return skippedIdentical }
    var skippedBusyCount: Int { stateLock.lock(); defer { stateLock.unlock() }; return skippedBusy }
    var skippedCadenceCount: Int { stateLock.lock(); defer { stateLock.unlock() }; return skippedCadence }
    private(set) var measuredFps: Double = 0
    private(set) var measuredMbps: Double = 0
    var onStateChange: (() -> Void)?

    private var lastEncodeMicros: UInt64 = 0
    /// Shapes a frame's bytes into the link. One for the life of the session
    /// and retuned with the profile rather than replaced, because it owns the
    /// thread that paces the wire and a second one would interleave two frames
    /// on the same socket. Only ever touched on the encode queue.
    private var pacer: Pacer?
    /// Sizes parity and the rate from what the client measured. Written from
    /// the control thread and read from the encode queue, so it is behind
    /// stateLock like everything else both of them touch.
    private let congestion: Congestion
    /// What the profile asked for: the wire budget, and the ceiling the encoder
    /// may never be configured above.
    private var profileBitrate = 0
    /// What the encoder is configured with right now: the wire budget less the
    /// parity the fragments are built with, and less whatever adaptation has
    /// taken off it. This is what the client is told - through
    /// SessionStats.targetBitrate, never through the profile - so it sits below
    /// the profile whenever parity is owed, which on a lossy link is always.
    /// The profile's own number is the user's and never moves.
    private var appliedBitrate = 0
    /// A retune rebuilds the encoder and costs a keyframe, so they are spaced
    /// out rather than chased.
    private var lastRetuneAt = Date.distantPast
    /// Whether the client said it reads packed audio. Defaults to the JSON
    /// form, which every version understands, so an older client is not sent a
    /// frame it would drop.
    private var clientBinaryAudio = false
    private var windowFrames = 0
    private var lastBytesSent = 0
    /// Visible luma comparison against the last frame encoded. Compares only
    /// each row's visible width, not alignment padding.
    private var lumaDetector = LumaChangeDetector()
    /// Per-stage host latency, measured on the encode and wire threads and
    /// read once a second by the stats timer. All fields sit behind stateLock.
    private var latencyWindow = HostLatencyWindow()
    private var lastLatency = HostLatency()
    private var frameTimings: [UInt64: HostFrameTiming] = [:]
    private var latencyTag: UInt64 = 0
    private var latencyLogTick = 0
    /// The newest captured frame waiting for the encoder, and whether the
    /// worker is already running.
    private var pendingFrame: CVPixelBuffer?
    private var pendingGeneration: UInt64 = 0
    private var pendingCaptureAt: UInt64 = 0
    private var draining = false
    /// At least this often a frame is encoded even if nothing changed.
    private let heartbeatInterval: TimeInterval = 1.0
    private var lastEncodeAt = Date.distantPast
    private var lastStatsAt = Date()
    private var statsTimer: DispatchSourceTimer?
    private var heartbeatTimer: DispatchSourceTimer?
    /// When the connected client last sent anything on the control channel.
    private var lastClientActivity = Date()
    /// Whether this client sends link reports (new peers do once a second).
    /// Older peers only send input, so they get a much longer idle allowance.
    private var clientReportsLink = false

    /// Display geometry from CoreGraphics, which is safe off the main thread.
    /// AppKit's NSScreen is main-thread-only and can be stale while a display
    /// is being reconfigured; names are cached from the main thread when
    /// available and fall back to the display id elsewhere.
    static func availableDisplays() -> [HostDisplay] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let names = displayNames()
        return ids.prefix(Int(count)).map { id in
            let mode = CGDisplayCopyDisplayMode(id)
            let pixelWidth = mode?.pixelWidth ?? 0
            let pixelHeight = mode?.pixelHeight ?? 0
            let bounds = CGDisplayBounds(id)
            let width = pixelWidth > 0 ? pixelWidth : max(1, Int(bounds.width.rounded()))
            let height = pixelHeight > 0 ? pixelHeight : max(1, Int(bounds.height.rounded()))
            let scale = bounds.width > 0 ? Double(width) / Double(bounds.width) : 1
            let name = names[id] ?? "Display \(id)"
            return HostDisplay(id: id, name: name, width: width, height: height,
                               scale: scale, main: CGDisplayIsMain(id) != 0,
                               refreshRate: ScreenSource.refreshRate(for: id))
        }
    }

    private static func displayNames() -> [CGDirectDisplayID: String] {
        if Thread.isMainThread {
            var names: [CGDirectDisplayID: String] = [:]
            for screen in NSScreen.screens {
                let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
                if id != 0, !screen.localizedName.isEmpty { names[id] = screen.localizedName }
            }
            displayNameLock.lock()
            displayNameCache = names
            displayNameLock.unlock()
            return names
        }
        displayNameLock.lock(); defer { displayNameLock.unlock() }
        return displayNameCache
    }

    /// The ports are defaults, overridable so an instrument can run a session
    /// without the numbers the shipping app binds.
    init(settings: StreamSettings,
         displayID: CGDirectDisplayID = CGMainDisplayID(),
         videoPort: UInt16 = 47900,
         controlPort: UInt16 = 47901,
         audioPort: UInt16 = 47902) throws {
        let clean = try settings.validated()
        self.settings = clean
        self.displayID = displayID
        self.congestion = Congestion(profileOverhead: clean.fecOverhead)
        self.profileBitrate = clean.bitrate
        self.appliedBitrate = clean.bitrate
        self.videoPort = videoPort
        self.controlPort = controlPort
        self.audioPort = audioPort
        self.converter = try I420Converter()
        // The pointer is mapped into the display being shared, from the start:
        // built against the main display it put every event on the wrong screen
        // whenever the session was sharing anything else.
        self.injector = InputInjector(screenBounds: Self.displayBounds(displayID))
    }

    /// The rectangle a display occupies in the coordinate space a posted event
    /// uses, falling back to the main display when the id no longer resolves.
    ///
    /// `CGDisplayBounds` returns an empty rectangle for a display that is not
    /// connected, and mapping into that would put every pointer event in the
    /// corner of the main display.
    static func displayBounds(_ id: CGDirectDisplayID) -> CGRect {
        let bounds = CGDisplayBounds(id)
        guard bounds.width > 0, bounds.height > 0 else { return CGDisplayBounds(CGMainDisplayID()) }
        return bounds
    }

    /// The rectangle a client's normalised pointer is mapped into: the shared
    /// display's own bounds.
    ///
    /// Read at the moment an event is injected rather than cached when the
    /// display was chosen, so a switch cannot leave the mapping on the screen it
    /// was built against.
    var pointerBounds: CGRect {
        stateLock.lock(); defer { stateLock.unlock() }
        return Self.displayBounds(displayID)
    }

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    var currentSettings: StreamSettings {
        stateLock.lock(); defer { stateLock.unlock() }
        return settings
    }

    /// The parity being sent right now, for the readout.
    var currentFEC: Double {
        stateLock.lock(); defer { stateLock.unlock() }
        return congestion.overhead(keyframe: false)
    }

    var counters: HostCounters {
        stateLock.lock(); defer { stateLock.unlock() }
        return HostCounters(frames: framesSent, packets: packetsSent, bytes: bytesSent,
                            skipped: framesSkipped, fps: measuredFps, mbps: measuredMbps,
                            latency: lastLatency)
    }

    var state: HostSessionState { stateSnapshot() }

    private func stateSnapshot(settings overrideSettings: StreamSettings? = nil,
                               displayID overrideDisplay: CGDirectDisplayID? = nil) -> HostSessionState {
        let displayList = displays
        stateLock.lock(); defer { stateLock.unlock() }
        var state = HostSessionState(hostName: HostName.current(),
                                     displays: displayList,
                                     displayID: overrideDisplay ?? displayID,
                                     settings: overrideSettings ?? settings,
                                     configured: configured,
                                     error: configurationError)
        state.binaryInput = true
        state.rtt = true
        // What this host reads, not what this session agreed: the packed form is
        // this build's, and a client that sees it sends its own copies packed. A
        // host from before it has no such field, and the client keeps writing
        // JSON, which is what every version decodes.
        state.binaryClipboard = true
        // What is true, not what was offered. The audio socket exists from the
        // client's bind alone, which says nothing about whether a datagram
        // reaches it, so the second half is the verdict the once-a-second
        // report draws; the clipboard's connection is a TCP stream and answers
        // for itself.
        senderLock.lock()
        let audioSocket = audioSender != nil
        let clipboardLive = clipboardSender?.isConnected == true
        senderLock.unlock()
        state.audioUDP = audioSocket && !audioLiveness.dead
        state.clipboardStream = clipboardLive
        return state
    }

    private func currentSender() -> VideoSender? {
        senderLock.lock(); defer { senderLock.unlock() }
        return sender
    }

    func start() throws {
        stateLock.lock(); running = true; stateLock.unlock()
        if displayObserver == nil {
            displayObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { [weak self] _ in self?.scheduleDisplayReconfigure() }
        }
        let channel = try ControlChannel.listen(port: controlPort)
        channel.keepalive = true
        control = channel
        channel.onMessage = { [weak self] message in
            guard let self else { return }
            self.stateLock.lock()
            self.lastClientActivity = Date()
            self.stateLock.unlock()
            switch message {
            case .input(let event):
                // The mapping's rectangle is read here, on the thread that
                // injects, so the injector's own field has one reader and one
                // writer: a display switch only moves the session's record.
                self.injector.updateScreenBounds(self.pointerBounds)
                self.injector.inject(event)
            case .clipboard(let payload):
                self.clipboard.apply(payload)
            case .configure(let requested):
                self.acceptConfiguration(requested)
            case .requestKeyframe:
                self.encodeQueue.async { self.encoder?.requestKeyframe() }
            case .audio:
                break
            case .link(let report):
                self.stateLock.lock(); self.clientReportsLink = true; self.stateLock.unlock()
                self.acceptLinkReport(report)
            case .display:
                // A viewer asking to change what this Mac shares. The host is
                // the only owner of that decision, so the request is ignored
                // rather than obeyed: the client's picker is gone, and a peer
                // that predates its removal is answered by nothing happening.
                break
            case .capabilities(let caps):
                self.stateLock.lock()
                self.clientBinaryAudio = caps.binaryAudio
                self.clientAudioPort = caps.audioPort ?? 0
                self.clientClipboardPort = caps.clipboardPort ?? 0
                self.clientBinaryClipboard = caps.readsPackedClipboard
                self.clientDisplayRefreshRate = caps.displayRefreshRate
                self.stateLock.unlock()
                self.openAudioSocket()
                self.openClipboardSocket()
            case .ping(let probe):
                // Echoed untouched, so the client can subtract its own stamp
                // from its own clock. Nothing is measured here: a host that
                // sized anything off this would need a clock the client trusts,
                // and the point of the round trip is that it needs none.
                _ = self.control?.send(pong: probe)
            case .pointerCapture(let locked):
                self.encodeQueue.async { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock(); let live = self.running; self.stateLock.unlock()
                    guard live else { return }
                    self.pointerLocked = locked
                    self.source?.setShowsCursor(locked)
                }
            case .hostAction(let action):
                DispatchQueue.main.async { HostActions.perform(action) }
            case .stats, .hostState, .pong:
                break
            }
        }
        clipboard.onCopy = { [weak self] payload in
            self?.sendClipboard(payload)
        }
        clipboard.start()
        channel.onConnected = { [weak self] peer in
            guard let self else { return }
            do {
                let created = try VideoSender(host: peer, port: self.videoPort)
                self.senderLock.lock()
                self.sender = created
                self.peerAddress = peer
                self.senderLock.unlock()
                // Counters are per client connection: a new client starts its
                // own received count at zero, so leaving the host's cumulative
                // total in place made a healthy reconnect read as ~98% loss.
                self.stateLock.lock()
                self.packetsSent = 0
                self.bytesSent = 0
                self.framesSent = 0
                self.windowFrames = 0
                self.lastBytesSent = 0
                self.measuredFps = 0
                self.measuredMbps = 0
                self.lastClientActivity = Date()
                self.clientReportsLink = false
                self.stateLock.unlock()
                _ = self.control?.send(hostState: self.state)
                NSLog("dz: client connected from %@", peer)
            } catch {
                self.stateLock.lock()
                self.configurationError = "could not open the video path: " + String(describing: error)
                self.stateLock.unlock()
                _ = self.control?.send(hostState: self.state)
                NSLog("dz: could not open the video path to %@: %@", peer, "\(error)")
            }
        }
        controlQueue.async { [weak self] in
            while let self, self.isRunning {
                do {
                    try channel.acceptAndRead()
                } catch {
                    if !self.isRunning { break }
                    NSLog("dz: control accept failed: %@", String(describing: error))
                    usleep(200_000)
                    continue
                }
                self.senderLock.lock()
                self.sender = nil
                self.audioSender?.close()
                self.audioSender = nil
                self.audioSenderPort = 0
                self.clipboardSender?.close()
                self.clipboardSender = nil
                self.clipboardSenderPort = 0
                self.peerAddress = nil
                self.senderLock.unlock()
                // Nothing to send to, so stop capturing and encoding. Left
                // running, a host with no client kept reading the screen,
                // converting it and encoding audio for nobody.
                self.suspendPipeline()
                self.injector.reset()
                NSLog("dz: client disconnected")
            }
        }

        let statsQueue = DispatchQueue(label: "dz.stats", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: statsQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Measure the real window instead of assuming the timer fired at
            // exactly one second: a late tick under load used to overstate
            // both rates by however late it was. Update the clock even when
            // no client is connected, so the first tick after a reconnect
            // does not divide a second of frames by minutes of idle time.
            let now = Date()
            let elapsed = max(0.05, now.timeIntervalSince(self.lastStatsAt))
            self.lastStatsAt = now
            guard let channel = self.control else { return }
            var sampledLatency: HostLatency? = nil
            self.stateLock.lock()
            let fps = Double(self.windowFrames) / elapsed
            self.windowFrames = 0
            self.measuredFps = fps
            // Throughput over the same measured window.
            let byteDelta = max(0, self.bytesSent - self.lastBytesSent)
            self.lastBytesSent = self.bytesSent
            let mbps = Double(byteDelta) * 8 / 1_000_000 / elapsed
            self.measuredMbps = mbps
            let targetFps = self.congestion.targetFrameRate(
                configured: self.settings.frameRate, adaptive: self.settings.adaptive)
            var stats = SessionStats(role: "host",
                                     fps: fps,
                                     mbps: mbps,
                                     framesSent: self.framesSent,
                                     packetsSent: self.packetsSent,
                                     bytesSent: self.bytesSent,
                                     framesSkipped: self.framesSkipped,
                                     targetFps: targetFps,
                                     timestampMicros: DispatchTime.now().uptimeNanoseconds / 1000)
            let parity = self.congestion.overhead(keyframe: false)
            stats.fecOverhead = parity
            stats.targetBitrate = self.appliedBitrate
            if let latency = self.latencyWindow.take() {
                self.lastLatency = latency
                sampledLatency = latency
                stats.captureToEncodeMs = latency.captureToEncodeMs
                stats.convertMs = latency.convertMs
                stats.encodeMs = latency.encodeMs
                stats.pacerWaitMs = latency.pacerWaitMs
                stats.sendMs = latency.sendMs
                stats.hostLatencyMs = latency.totalMs
            } else {
                self.lastLatency = HostLatency()
            }
            self.stateLock.unlock()
            _ = channel.send(stats: stats)
            if let latency = sampledLatency {
                self.latencyLogTick += 1
                if self.latencyLogTick % 5 == 0 {
                    NSLog("dz: host latency capture→encode %.1f ms, convert %.1f ms, encode %.1f ms, pacer wait %.1f ms, send %.1f ms, total %.1f ms",
                          latency.captureToEncodeMs, latency.convertMs, latency.encodeMs,
                          latency.pacerWaitMs, latency.sendMs, latency.totalMs)
                }
            }
            // The same tick, the same second: whether the audio path the panel
            // was told about is real. Nothing else looks, and nothing else can.
            self.judgeAudioPath()
            // A client that slept or vanished without a FIN keeps the host
            // capturing and encoding for nobody. TCP keepalive is the primary
            // detector; this is only a long fallback so a jittery control
            // channel is not torn down while the client is still alive.
            self.stateLock.lock()
            let clientAge = Date().timeIntervalSince(self.lastClientActivity)
            let linkReports = self.clientReportsLink
            self.stateLock.unlock()
            let limit: TimeInterval = linkReports ? 30 : 60
            if self.currentSender() != nil, clientAge > limit {
                NSLog("dz: client silent for %.1fs; closing control connection", clientAge)
                channel.closeConnection()
            }
            // Host stats are read from the panel; without this tick the host's
            // own rows froze after the first render.
            self.onStateChange?()
        }
        timer.resume()
        statsTimer = timer
        let heartbeat = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dz.host.heartbeat"))
        heartbeat.schedule(deadline: .now() + 0.5, repeating: 0.5)
        heartbeat.setEventHandler { [weak self] in
            guard let self else { return }
            self.encodeQueue.async { self.heartbeatTick() }
        }
        heartbeat.resume()
        heartbeatTimer = heartbeat
        onStateChange?()
    }

    private func scheduleDisplayReconfigure() {
        displayChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconfigureForDisplayChange() }
        displayChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The shared display changed mode, resolution, or arrangement. Rebuild
    /// capture and encoder at the new pixel size; if only another display came
    /// or went, just publish the refreshed list.
    private func reconfigureForDisplayChange() {
        stateLock.lock()
        let current = settings
        let id = displayID
        stateLock.unlock()
        let expected = try? settingsForDisplay(current, display: id)
        if let expected, expected.width == current.width, expected.height == current.height {
            _ = control?.send(hostState: state)
            onStateChange?()
            return
        }
        acceptConfiguration(nil, on: id)
    }

    /// Stops capture and audio because there is no one to send to.
    ///
    /// The session stays alive and keeps listening, so the next client simply
    /// configures it again and everything restarts.
    private func suspendPipeline() {
        encodeQueue.sync {
            // Both rebuild and teardown run on this queue, so audioSource has
            // one owner; stopping it from the control thread raced a rebuild
            // that was assigning the new capture.
            audioSource?.stop()
            audioSource = nil
            source?.stop()
            source = nil
            pointerLocked = false
            // Nothing to send to, so a frame still being paced stops here
            // rather than trickling out to a peer that has gone.
            pacer?.cancel()
            stateLock.lock(); frameTimings.removeAll(); stateLock.unlock()
            // Tell the encoder the stream is over before releasing it, or it
            // deinits with a picture outstanding and complains.
            if let encoder { for packet in (try? encoder.finish()) ?? [] { _ = packet } }
            encoder = nil
            lumaDetector.reset()
        }
        // The reset goes on the audio queue: an audio callback may be inside
        // push() right now, and the encoder's own lock would serialise the two
        // but leave either order - queuing it means the block that is being
        // filled is finished before it is dropped. The pipe is read from the
        // same queue, so it is cleared there too.
        audioQueue.sync {
            self.stateLock.lock(); self.audioPipe = nil; self.stateLock.unlock()
            self.audioBlock.reset()
        }
        stateLock.lock()
        configured = false
        // Retire any capture start that is still in flight, so its completion
        // cannot mark the suspended pipeline configured again.
        captureGeneration &+= 1
        // Nothing to capture for, so nothing to retry: a stream that was being
        // restarted would otherwise keep trying until its attempts ran out.
        captureRetry?.cancel()
        captureRetry = nil
        captureFailures = 0
        // Nobody is connected, so nobody has advertised an audio socket or a
        // clipboard port: the next client negotiates its own, and the audio
        // path's verdict starts again with it.
        clientAudioPort = 0
        clientClipboardPort = 0
        clientBinaryAudio = false
        clientBinaryClipboard = false
        clientDisplayRefreshRate = nil
        clientReportsLink = false
        clientAudioTotal = 0
        audioSentAtLastLook = 0
        audioReports = 0
        audioReportsAtLastLook = 0
        audioLiveness = AudioLiveness()
        stateLock.unlock()
        _ = control?.send(hostState: state)
        onStateChange?()
    }

    /// The client says what actually arrived. The host has no other way to
    /// know: it can see what it sent, not what the link dropped.
    private func acceptLinkReport(_ report: LinkReport) {
        if let audio = report.audio {
            // Delta, like every other counter on this report, and this is what
            // the audio path's verdict is drawn from: the host can see what it
            // sent, never what arrived. Counted as well as accumulated, because
            // the accumulator cannot tell a report that carried zero from a
            // report that never came, and the verdict has to.
            stateLock.lock()
            clientAudioTotal += Int(audio)
            audioReports += 1
            stateLock.unlock()
        }
        stateLock.lock()
        congestion.absorb(report)
        congestion.setMinimumOverhead(parityFloor(bitrate: appliedBitrate, settings: settings))
        let overhead = congestion.overhead(keyframe: false)
        let wanted = congestion.bitrate(configured: profileBitrate, adaptive: settings.adaptive)
        let current = appliedBitrate
        let due = Date().timeIntervalSince(lastRetuneAt) > 5
        let retune = due && Congestion.worthRetuning(from: current, to: wanted)
        if retune { lastRetuneAt = Date() }
        stateLock.unlock()

        // The audio path's own counters ride on the same report, so the log
        // line that already says what the link lost says what audio lost too.
        // These are the numbers the audit found nowhere: the receiver's
        // underruns, the frames parity rebuilt, and the ones that arrived after
        // being given up on.
        NSLog("dz: link received=%d erased=%d dropped=%d released=%d coalesced=%d presented=%d audio=%d repaired=%d underruns=%d late=%d -> parity %.3f, rate %d",
              report.received, report.erased ?? 0, report.dropped, report.released ?? 0,
              report.coalesced ?? 0, report.presented ?? 0,
              report.audio ?? 0, report.audioRecovered ?? 0,
              report.audioUnderruns ?? 0, report.audioLate ?? 0,
              overhead, retune ? wanted : current)
        // The pacer prices what the wire is actually asked to carry, and parity
        // is the larger half of that difference once the link has been measured.
        // It used to price the profile's ratio while the fragments were built
        // with this one, so a link driven to 0.396 was fed for 0.10 - 27% less
        // than its own wire needed, on top of every other deficit - and a clean
        // link, where the controller wants parity near zero while the one-block
        // floor still sends a block, hid the same mismatch.
        // On the encode queue because that is the thread that owns the pacer.
        encodeQueue.async { [weak self] in self?.pacer?.retune(parity: overhead) }
        if retune { applyBitrate(wanted) }
    }

    /// Rebuilds the encoder at a new rate.
    ///
    /// Capture keeps running: only the encoder is replaced, and a fresh encoder
    /// starts with a keyframe, which is what a rate change needs anyway. So the
    /// cost of this is one hitch and one keyframe rather than a new session.
    ///
    /// A pinned session arrives here too. Its budget does not follow the link,
    /// but the parity taken out of that budget does, so the encoder's rate moves
    /// with it - and only when the move is worth the keyframe it costs, which is
    /// what acceptLinkReport's hysteresis decides. The profile stays the ceiling
    /// either way: nothing here can configure the encoder above the number the
    /// user set.
    private func applyBitrate(_ bitrate: Int) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            var next = self.settings
            let ceiling = self.profileBitrate
            let current = self.appliedBitrate
            let generation = self.captureGeneration
            let active = self.configured && self.running
            self.stateLock.unlock()
            guard active, self.currentSender() != nil, ceiling > 0, bitrate > 0 else { return }
            // The controller already priced parity out of the profile budget;
            // do not floor the encoder above the data share it returned.
            next.bitrate = min(ceiling, max(1, bitrate))
            guard next.bitrate != current, let replacement = try? AV1Encoder(settings: next) else { return }
            // A stop or rebuild may have retired this pipeline while the
            // replacement was being built.
            self.stateLock.lock()
            let stillActive = self.configured && self.running && self.captureGeneration == generation
            self.stateLock.unlock()
            guard stillActive, self.currentSender() != nil else {
                _ = try? replacement.finish()
                return
            }
            // The old encoder is told the stream has ended, so its last
            // pictures still go out and it does not deinit with one outstanding.
            _ = try? self.encoder?.finish()
            self.encoder = replacement
            self.lumaDetector.reset()
            self.lastEncodeAt = .distantPast
            self.lastEncodeMicros = 0
            self.applyPacing(next)
            // Then the parity. applyPacing has just re-seeded the pacer with the
            // PROFILE's ratio, which is not what the next frames are built with,
            // and the next link report is up to a second away: priced with the
            // ratio in force now, the bucket is fed for exactly the budget. This
            // is the same mismatch c58f852 fixed on the report path, and a
            // rebuild is the other way into it.
            self.stateLock.lock()
            self.appliedBitrate = next.bitrate
            self.congestion.setMinimumOverhead(
                self.parityFloor(bitrate: next.bitrate, settings: next))
            let parity = self.congestion.overhead(keyframe: false)
            self.stateLock.unlock()
            self.pacer?.retune(parity: parity)
            // Nothing in the reported profile changed, so nothing is reported:
            // the rate the encoder is running at is a counter, and the counters
            // ride in SessionStats. Writing it back here is what used to walk
            // the panel's own control down with the link.
            NSLog("dz: rate now %d kbps, from %d", next.bitrate / 1000, current / 1000)
        }
    }

    /// Sends one Opus frame the way the client said it can read it.
    ///
    /// On the audio socket when the client advertised one: its own port, its own
    /// framing, and parity sized from the same measured loss the video path's
    /// parity comes from. On the control stream otherwise, which is what every
    /// version from before the audio path understands - the frames there are
    /// still useful, they just queue behind a clipboard pasted on the host.
    private func sendAudio(_ packet: Data) {
        stateLock.lock()
        let binary = clientBinaryAudio
        // The link's measured loss, which is the same link and the same
        // controller that sizes a video frame's parity.
        let overhead = congestion.overhead(keyframe: false)
        stateLock.unlock()
        if let sender = currentAudioSender() {
            let stamp = DispatchTime.now().uptimeNanoseconds / 1000
            sender.send(audioBlock.push(packet, timestampMicros: stamp,
                                        parityOverhead: overhead))
            return
        }
        if binary {
            _ = control?.sendPacked(audio: packet)
        } else {
            _ = control?.send(audio: packet)
        }
    }

    /// Judges the audio path once a second, and gives up on it when it has
    /// stopped delivering.
    ///
    /// Called from the stats timer, which is the only thing on this end that
    /// runs whether or not there is audio to send. The two numbers are this
    /// host's send counter and the client's receive total; neither end can see
    /// both, which is why the report exists.
    private func judgeAudioPath() {
        senderLock.lock()
        let sender = audioSender
        senderLock.unlock()
        guard let sender else { return }
        let sent = sender.sent
        stateLock.lock()
        let pushed = sent > audioSentAtLastLook
        audioSentAtLastLook = sent
        guard !audioLiveness.dead else {
            stateLock.unlock()
            return
        }
        let reported = audioReports != audioReportsAtLastLook
        audioReportsAtLastLook = audioReports
        audioLiveness.observe(clientTotal: clientAudioTotal, sent: pushed, reported: reported)
        let dead = audioLiveness.dead
        stateLock.unlock()
        guard dead else { return }
        fallBackToControlStream()
    }

    /// Puts audio back on the control stream, for the rest of the session.
    ///
    /// Sticky rather than probing: a port that dropped a second of datagrams
    /// will drop the next second too, and flapping between two paths delivers
    /// the same frames twice, once in order and once late. The control stream
    /// is the path every version already reads, so a slow session is the worst
    /// case here rather than a silent one - and it is what the client's own
    /// socket was supposed to be better than.
    private func fallBackToControlStream() {
        senderLock.lock()
        audioSender?.close()
        audioSender = nil
        audioSenderPort = 0
        senderLock.unlock()
        NSLog("dz: the client's audio socket has taken nothing for %d s; audio is back on the control stream",
              Int32(AudioLiveness.deadAfter))
        // The panel and the client both read this field, and it now says what
        // is true: sending the state again is how they find out it changed.
        _ = control?.send(hostState: self.state)
    }

    /// Closes a block that a quiet stream left open.
    ///
    /// Called on every capture callback that produced no audio. The comparison
    /// is against the block's own last frame rather than against a timer: half
    /// the callbacks carry less than a frame, and only a real gap in what the
    /// gate produced crosses this.
    private func closeIdleAudioBlock() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        guard audioBlock.isOpen, audioBlock.lastFrameMicros != 0,
              now &- audioBlock.lastFrameMicros > 60_000 else { return }
        stateLock.lock()
        let overhead = congestion.overhead(keyframe: false)
        stateLock.unlock()
        let parity = audioBlock.flush(timestampMicros: now, parityOverhead: overhead)
        guard !parity.isEmpty, let sender = currentAudioSender() else { return }
        sender.send(parity)
    }

    /// Opens the audio socket the client asked for, once.
    ///
    /// A client that offers no port, or an address this host cannot resolve,
    /// leaves audio on the control stream for the rest of the session rather
    /// than being retried fifty times a second.
    private func openAudioSocket() {
        stateLock.lock()
        let port = clientAudioPort
        stateLock.unlock()
        // Never hold senderLock while taking stateLock. HostSession.state reads
        // stateLock then senderLock; this path used to do the reverse, so a
        // capability message and a state snapshot could deadlock each other.
        // The sender is installed under senderLock alone; the liveness reset
        // takes stateLock after senderLock is released.
        senderLock.lock()
        if port == audioSenderPort {
            senderLock.unlock()
            return
        }
        audioSender?.close()
        audioSender = nil
        audioSenderPort = 0
        let failedPeer = peerAddress
        guard port != 0 else {
            senderLock.unlock()
            return
        }
        guard let peer = failedPeer, let created = try? AudioSender(host: peer, port: port) else {
            senderLock.unlock()
            NSLog("dz: no audio socket to %@:%d; audio stays on the control stream",
                  failedPeer ?? "?", Int(port))
            return
        }
        // Keep the old sender unpublished until its replacement has a clean
        // liveness baseline. Installing first let judgeAudioPath snapshot the
        // new sender's sent=0 against the old totals and could declare a healthy
        // socket dead. Locks are never nested: senderLock -> stateLock remains
        // forbidden because HostSession.state reads them in the opposite order.
        senderLock.unlock()
        // The client's report counter is cumulative for the session. On a
        // mid-session renegotiation it is already positive; baseline the new
        // socket at that total instead of zero so only new arrivals confirm it.
        stateLock.lock()
        audioSentAtLastLook = 0
        audioReports = 0
        audioReportsAtLastLook = 0
        audioLiveness = AudioLiveness(baseline: clientAudioTotal)
        stateLock.unlock()
        // A disconnect or newer capability can retire this port while the
        // baseline was being reset. Check under stateLock without senderLock
        // (the locks are never nested), then under senderLock check the peer.
        stateLock.lock()
        let stillWanted = running && clientAudioPort == port
        stateLock.unlock()
        guard stillWanted else { created.close(); return }
        senderLock.lock()
        guard peerAddress == peer else {
            senderLock.unlock()
            created.close()
            return
        }
        audioSender = created
        audioSenderPort = port
        senderLock.unlock()
        NSLog("dz: audio to %@:%d, off the control stream", peer, Int(port))
    }

    /// Opens the clipboard's own connection, once, to the port the client
    /// offered.
    ///
    /// The same shape as the audio socket and for the same reason: a client that
    /// offers no port - every version before this one - leaves the clipboard on
    /// the control stream for the whole session, and so does a port this host
    /// cannot reach. It is not retried, because a paste is not worth opening a
    /// socket a second for; the client opens a new one when it reconnects.
    private func openClipboardSocket() {
        stateLock.lock()
        let port = clientClipboardPort
        stateLock.unlock()
        if port == 0 {
            senderLock.lock()
            clipboardSender?.close()
            clipboardSender = nil
            clipboardSenderPort = 0
            senderLock.unlock()
            return
        }
        // Off the control thread, which carries input: a connect that has to
        // wait for its deadline is seconds of the very thread this connection
        // exists to keep free.
        clipboardQueue.async { [weak self] in
            guard let self else { return }
            stateLock.lock()
            let stillWanted = port == self.clientClipboardPort
            stateLock.unlock()
            senderLock.lock()
            let unchanged = port == self.clipboardSenderPort
            let peer = self.peerAddress
            senderLock.unlock()
            guard stillWanted, !unchanged else { return }

            var opened: ClipboardStream?
            if port != 0, let peer {
                if let created = try? ClipboardStream.connect(host: peer, port: port) {
                    // A paste that arrives on this connection is applied exactly
                    // as one that arrives on the control stream: which
                    // connection a payload came from is not part of what it says.
                    created.onPayload = { [weak self] payload in self?.clipboard.apply(payload) }
                    created.startReading()
                    opened = created
                } else {
                    NSLog("dz: no clipboard connection to %@:%d; the clipboard stays on the control stream",
                          peer, Int(port))
                }
            }

            // The connect can block for seconds while the peer disconnects or
            // a new client with another port replaces it. Never install the
            // result unless this session and port still want it; a stale
            // outgoing socket would otherwise send later clipboard copies to
            // the previous client and look "unchanged" to the next one.
            stateLock.lock()
            let stillRunning = running && clientClipboardPort == port && clientClipboardPort != 0
            stateLock.unlock()
            senderLock.lock()
            let peerStillSame = peer != nil && peerAddress == peer
            if !stillRunning || !peerStillSame {
                senderLock.unlock()
                opened?.close()
                return
            }
            clipboardSender?.close()
            clipboardSender = opened
            clipboardSenderPort = opened == nil ? 0 : port
            senderLock.unlock()
            if let peer, opened != nil {
                NSLog("dz: clipboard to %@:%d, off the control stream", peer, Int(port))
            }
            // What the client is told about this path is read from the
            // connection itself (state.clipboardStream), so a connection that
            // dies later is reported as dead rather than as opened.
        }
    }

    /// Where the host's own copy goes: the clipboard's connection when the
    /// client opened one, the control stream otherwise.
    ///
    /// Decided at the moment of sending rather than remembered, so a connection
    /// that has gone away puts the next paste back on the stream that always
    /// worked instead of losing it.
    private func sendClipboard(_ payload: ClipboardPayload) {
        senderLock.lock()
        let stream = clipboardSender
        senderLock.unlock()
        // Which alphabet, decided where the paste is handed over and not where
        // the connection was opened: a client that said it reads the packed form
        // gets it on either path, and one from before that keeps the JSON.
        stateLock.lock()
        let packed = clientBinaryClipboard
        stateLock.unlock()
        // A connection that is up is not a connection that will take the frame:
        // the write is asynchronous, and the one that fails closes the
        // connection and loses the paste with it. So this one paste is retried
        // on the stream that always carries it, which is the difference between
        // a clipboard that is slower than it was and one that is silent.
        if let stream, stream.isConnected, stream.send(payload, packed: packed, then: { [weak self] sent in
            guard !sent else { return }
            NSLog("dz: the clipboard connection did not take the paste; sending it on the control stream")
            _ = self?.control?.send(clipboard: payload, packed: packed)
        }) { return }
        _ = control?.send(clipboard: payload, packed: packed)
    }

    private func currentAudioSender() -> AudioSender? {
        senderLock.lock(); defer { senderLock.unlock() }
        return audioSender
    }

    /// Switches which display is shared, rebuilding capture for it.
    ///
    /// The client is authoritative about the size, so the settings it asked
    /// for are re-applied against the new display's native resolution rather
    /// than carried across as a pixel count.
    ///
    /// This is the host's own decision and the only way into it: the client has
    /// no counterpart. It is called from the host's picker, which lives on this
    /// Mac, and never from a message that arrives on the wire.
    /// Applies a profile change from the host's own panel while hosting.
    func applySettings(_ settings: StreamSettings) {
        acceptConfiguration(settings)
    }

    func switchDisplay(to id: CGDirectDisplayID) {
        guard displays.contains(where: { $0.id == id }) else {
            // A display can disappear between the picker's last refresh and
            // this call. Saying so is the difference between a picker that
            // quietly does nothing and a session that explains why.
            NSLog("dz: cannot share display %u: it is not connected", id)
            stateLock.lock()
            configurationError = "display \(id) is no longer connected"
            stateLock.unlock()
            _ = control?.send(hostState: state)
            self.onStateChange?()
            return
        }
        acceptConfiguration(nil, on: id)
    }

    private func acceptConfiguration(_ requested: StreamSettings?, on target: CGDirectDisplayID? = nil) {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let display = target ?? self.displayID
            let requestedSettings = requested ?? self.settings
            let live = self.running
            self.stateLock.unlock()
            guard live else { return }
            do {
                // Validation first, and it is the whole transaction: nothing is
                // torn down until the display and the encoder are known to be
                // good, so a switch that cannot happen leaves the session that
                // was working exactly as it was.
                let accepted = try self.settingsForDisplay(requestedSettings, display: display)
                let initialBitrate = self.initialEncoderBitrate(for: accepted)
                // With nobody connected there is nothing to send. Starting
                // capture here lit the screen-recording indicator for a
                // session that was not showing anything anywhere.
                if self.currentSender() != nil {
                    try self.rebuild(with: accepted, display: display,
                                     encoderBitrate: initialBitrate)
                } else {
                    self.stateLock.lock(); self.configured = false; self.stateLock.unlock()
                }
                self.stateLock.lock()
                self.settings = accepted
                self.displayID = display
                if self.configurationError == nil || !self.configurationError!.hasPrefix("audio capture") {
                    self.configurationError = nil
                }
                self.profileBitrate = accepted.bitrate
                // The encoder starts inside the profile's wire budget, with
                // the profile's parity and the minimum-one-block floor already
                // paid out of it.
                self.appliedBitrate = initialBitrate
                self.congestion.reset(profileOverhead: accepted.fecOverhead)
                self.congestion.setMinimumOverhead(
                    self.parityFloor(bitrate: initialBitrate, settings: accepted))
                let initialParity = self.congestion.overhead(keyframe: false)
                self.stateLock.unlock()
                self.pacer?.retune(parity: initialParity)
                NSLog("dz: sharing display %u at %dx%d, pointer mapped into %@",
                      display, accepted.width, accepted.height,
                      NSStringFromRect(HostSession.displayBounds(display)))
                _ = self.control?.send(hostState: self.state)
                self.onStateChange?()
            } catch {
                // The display or the encoder refused the new shape and the old
                // pipeline is untouched: the settings and the display stay as
                // they were, so the viewer keeps the picture it had rather than
                // losing it to a switch that failed.
                NSLog("dz: cannot share display %u: %@", display, String(describing: error))
                self.stateLock.lock()
                self.configurationError = "cannot share display \(display): " + String(describing: error)
                self.stateLock.unlock()
                _ = self.control?.send(hostState: self.state)
                self.onStateChange?()
            }
        }
    }

    private func settingsForDisplay(_ requested: StreamSettings,
                                    display wanted: CGDirectDisplayID) throws -> StreamSettings {
        var accepted = try requested.validated()
        // No fall back to "whichever display came first": that shares a screen
        // nobody chose, and the picture is the only place it shows.
        guard let display = displays.first(where: { $0.id == wanted }) else {
            throw CaptureError.noDisplay
        }
        // The display decides the size. Whatever pixel count the profile
        // carries, the fraction of this display is what was asked for, so
        // picking a 5K panel streams at 5K and a 1080p one at 1080p.
        accepted.resolutionScale = max(0.1, min(1.0, accepted.resolutionScale ?? 1.0))
        let scaled = StreamSettings.scaledSize(displayWidth: display.width,
                                               displayHeight: display.height,
                                               resolutionScale: accepted.resolutionScale)
        accepted.width = scaled.width
        accepted.height = scaled.height
        stateLock.lock()
        let refresh = clientDisplayRefreshRate
        stateLock.unlock()
        let hostRefresh = display.refreshRate ?? 240
        let cap = max(30, min(240, min(refresh ?? 240, hostRefresh)))
        accepted.frameRate = min(accepted.frameRate, cap)
        return accepted
    }

    /// The smallest parity fraction the wire can carry while FEC is on: one
    /// parity block per frame, as a fraction of the average frame's data
    /// fragments. The controller may want less on a clean link, but
    /// `FEC.parityCount` never sends less than one block.
    private func parityFloor(bitrate: Int, settings: StreamSettings) -> Double {
        guard settings.fecOverhead > 0, bitrate > 0, settings.frameRate > 0 else { return 0 }
        let payload = max(1, settings.packetSize - VideoPacket.headerSize)
        let averageBytes = Double(bitrate) / 8 / Double(settings.frameRate)
        let fragments = max(1, Int((averageBytes / Double(payload)).rounded(.up)))
        let blocks = (fragments + FEC.videoBlockSize - 1) / FEC.videoBlockSize
        return Double(blocks) / Double(fragments)
    }

    /// The encoder's starting bitrate, with the profile's parity and the
    /// minimum-one-block floor already paid out of the wire budget.
    private func initialEncoderBitrate(for settings: StreamSettings) -> Int {
        let probe = Congestion(profileOverhead: settings.fecOverhead)
        probe.setMinimumOverhead(parityFloor(bitrate: settings.bitrate, settings: settings))
        let first = probe.bitrate(configured: settings.bitrate, adaptive: settings.adaptive)
        probe.setMinimumOverhead(parityFloor(bitrate: first, settings: settings))
        return probe.bitrate(configured: settings.bitrate, adaptive: settings.adaptive)
    }

    /// Applies a profile to the pacer, creating it the first time.
    ///
    /// The counters are wired here because they are counted by the pacer as the
    /// datagrams actually leave, on its own thread, which is the only place
    /// that knows what was sent rather than what was handed over.
    private func applyPacing(_ settings: StreamSettings) {
        if let pacer { pacer.retune(settings: settings); return }
        guard let created = Pacer(settings: settings) else { return }
        created.onFrameSent = { [weak self] tag, _, firstSentAt, finishedAt, packets, bytes in
            guard let self else { return }
            self.stateLock.lock()
            self.packetsSent += packets
            self.bytesSent += bytes
            if let timing = self.frameTimings.removeValue(forKey: tag) {
                self.latencyWindow.add(timing, firstSentAt: firstSentAt, finishedAt: finishedAt)
            }
            self.stateLock.unlock()
        }
        pacer = created
    }

    private func rebuild(with accepted: StreamSettings, display: CGDirectDisplayID,
                         encoderBitrate: Int? = nil) throws {
        // The encoder first: it is the one step here that can refuse the new
        // shape, and a refusal must leave the session that was working alone.
        // Everything below this line replaces what is running.
        var encoderSettings = accepted
        encoderSettings.bitrate = encoderBitrate ?? initialEncoderBitrate(for: accepted)
        let nextEncoder = try AV1Encoder(settings: encoderSettings)

        stateLock.lock()
        captureGeneration &+= 1
        let generation = captureGeneration
        captureRetry?.cancel()
        captureRetry = nil
        captureFailures = 0
        // The pipeline is installed before capture starts, but it is not
        // configured until capture is actually running.
        configured = false
        stateLock.unlock()

        // A frame of the old shape already being spread on the wire must not
        // delay the new keyframe or arrive after it. The next send clears the
        // cancellation, so the pacer itself stays in place for the new stream.
        pacer?.cancel()
        stateLock.lock(); frameTimings.removeAll(); stateLock.unlock()
        source?.stop()
        source = nil
        if let current = encoder { for packet in (try? current.finish()) ?? [] { _ = packet } }
        encoder = nil

        audioSource?.stop()
        audioSource = nil
        // Drain callbacks queued by the old capture before replacing its pipe.
        audioQueue.sync {
            self.stateLock.lock(); self.audioPipe = nil; self.stateLock.unlock()
            self.audioBlock.reset()
        }
        // Zero kbps is off: no capture stream, no encoder, no messages. Capture
        // is the expensive half and it runs whether or not anything is audible.
        // The pipe is owned by audioQueue, so the capture callback that runs on
        // the capture queue does not read it: it reads it inside the block it
        // hands to the queue, which is the only place it is pushed anyway.
        var pipe: AudioPipe?
        if accepted.audioKbps > 0 {
            do {
                pipe = try AudioPipe(bitrate: accepted.audioKbps * 1000)
            } catch {
                NSLog("dz: audio pipe failed on display %u: %@", display, String(describing: error))
                self.audioCaptureFailed(error, generation: generation)
            }
        }
        stateLock.lock(); audioPipe = pipe; stateLock.unlock()
        if accepted.audioKbps > 0, pipe != nil {
            let nextAudio = AudioSource(displayID: display)
            nextAudio.onError = { [weak self] error in
                NSLog("dz: audio capture stopped on display %u: %@", display, String(describing: error))
                self?.audioCaptureFailed(error, generation: generation)
            }
            // Audio leaves on its own socket when the client offered one, and on
            // the control stream when it did not. This closure only decides what
            // to encode and when; where it goes is sendAudio's.
            nextAudio.onAudio = { [weak self] buffer in
                guard let self, self.currentSender() != nil else { return }
                guard let samples = AudioInput.samples(from: buffer), !samples.isEmpty else { return }
                self.audioQueue.async {
                    self.stateLock.lock()
                    let pipe = self.audioPipe
                    self.stateLock.unlock()
                    guard let pipe else { return }
                    let packets = pipe.push(samples)
                    guard !packets.isEmpty else {
                        // The silence gate is holding the stream back. Null
                        // frames leave a block half filled, and that block has to
                        // be closed here or the tail of the phrase waits for the
                        // next sound: the capture callback keeps running through
                        // the quiet, so this is where the boundary is visible.
                        self.closeIdleAudioBlock()
                        return
                    }
                    for packet in packets {
                        self.sendAudio(packet)
                    }
                }
            }
            audioSource = nextAudio
            Task { [weak self] in
                do {
                    try await nextAudio.start()
                } catch {
                    NSLog("dz: audio capture failed on display %u: %@", display, String(describing: error))
                    self?.audioCaptureFailed(error, generation: generation)
                    return
                }
                if self == nil { nextAudio.stop() }
            }
        }
        let nextSource = ScreenSource(settings: accepted, displayID: display)
        nextSource.setShowsCursor(pointerLocked)
        encoder = nextEncoder
        source = nextSource
        lastEncodeMicros = 0
        lumaDetector.reset()
        lastEncodeAt = .distantPast
        applyPacing(encoderSettings)
        nextSource.onFrame = { [weak self] buffer in
            guard let self else { return }
            self.enqueueFrame(buffer, generation: generation)
        }
        // A stream that stops after it started - a revoked permission, a
        // display that went away, a sleeping panel - is the same event to a
        // viewer as a start that failed: the picture stops. It used to be an
        // NSLog, which is why the session went black with nothing to restart it.
        nextSource.onError = { [weak self] error in
            guard let self else { return }
            NSLog("dz: capture stopped on display %u: %@", display, String(describing: error))
            self.captureFailed(error, generation: generation)
        }

        Task { [weak self] in
            do {
                try await nextSource.start()
            } catch {
                self?.captureFailed(error, generation: generation)
                return
            }
            guard let self else { nextSource.stop(); return }
            self.stateLock.lock()
            let current = self.captureGeneration
            let stillCurrent = current == generation && self.running
            if stillCurrent {
                self.captureFailures = 0
                self.configured = true
                if self.configurationError == nil || !self.configurationError!.hasPrefix("audio capture") {
                    self.configurationError = nil
                }
            }
            self.stateLock.unlock()
            guard stillCurrent else { nextSource.stop(); return }
            NSLog("dz: capture running on display %u at %dx%d",
                  display, accepted.width, accepted.height)
            _ = self.control?.send(hostState: self.stateSnapshot(settings: accepted, displayID: display))
            self.onStateChange?()
        }
    }

    private func audioCaptureFailed(_ error: Error, generation: UInt64) {
        stateLock.lock()
        guard running, generation == captureGeneration else {
            stateLock.unlock()
            return
        }
        configurationError = "audio capture: " + String(describing: error)
        stateLock.unlock()
        _ = control?.send(hostState: state)
        onStateChange?()
    }

    /// A capture stream that is not running: report it, then try again.
    ///
    /// One path for a start that threw and for a stream that stopped after it
    /// started, because to a viewer they are the same event - a picture that
    /// stopped changing. The state carries the reason and the attempt number,
    /// so a session can no longer be configured, black, and silent at once.
    private func captureFailed(_ error: Error, generation: UInt64) {
        stateLock.lock()
        guard running, generation == captureGeneration else {
            // A stream from a configuration that has already been replaced:
            // its failure says nothing about the one that runs now.
            stateLock.unlock()
            return
        }
        captureFailures += 1
        let attempt = captureFailures
        let retrying = CaptureRecovery.retries(after: attempt)
        let delay = CaptureRecovery.delay(after: attempt)
        let display = displayID
        configured = false
        configurationError = "capture is not running (attempt \(attempt)): " + String(describing: error)
        stateLock.unlock()

        NSLog("dz: capture failure %d on display %u (%@): %@", attempt, display,
              retrying ? String(format: "retrying in %.2fs", delay) : "giving up",
              String(describing: error))
        _ = control?.send(hostState: state)
        onStateChange?()
        guard retrying else { return }

        let work = DispatchWorkItem { [weak self] in self?.restartCapture(generation) }
        stateLock.lock()
        captureRetry?.cancel()
        captureRetry = work
        stateLock.unlock()
        encodeQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Starts the current display's capture again.
    ///
    /// Only the capture stream is rebuilt. The encoder, the pacer and the
    /// session's geometry are left alone: a stream that stopped says nothing
    /// about them, and rebuilding the pipeline for a stream that may come back
    /// would cost a keyframe and a hitch every retry.
    private func restartCapture(_ generation: UInt64) {
        stateLock.lock()
        let live = running
        let current = captureGeneration
        let target = displayID
        stateLock.unlock()
        guard live, current == generation, currentSender() != nil, let source else { return }
        Task { [weak self] in
            do {
                try await source.start()
            } catch {
                self?.captureFailed(error, generation: generation)
                return
            }
            guard let self else { return }
            self.stateLock.lock()
            let still = self.captureGeneration == generation && self.running
            if still {
                self.captureFailures = 0
                self.configured = true
                self.configurationError = nil
            }
            self.stateLock.unlock()
            guard still else { source.stop(); return }
            // The client may have been staring at a stale reference while
            // capture was down; give it a fresh starting point.
            self.encoder?.requestKeyframe()
            NSLog("dz: capture restarted on display %u", target)
            _ = self.control?.send(hostState: self.state)
            self.onStateChange?()
        }
    }

    /// Hands the newest captured frame to the encoder worker.
    ///
    /// One slot, not a queue: an arriving frame replaces whatever was waiting,
    /// so the encoder always works on the freshest picture and latency stays
    /// flat. The worker loops until the slot is empty instead of returning to
    /// wait for the next capture callback: an encoder that finishes mid-frame
    /// used to sit idle until the next vsync, which quantised the frame rate to
    /// 60 divided by the encode time and wasted roughly half the wall clock.
    private func enqueueFrame(_ buffer: CVPixelBuffer, generation: UInt64) {
        let captureAt = DispatchTime.now().uptimeNanoseconds
        stateLock.lock()
        pendingFrame = buffer
        pendingGeneration = generation
        pendingCaptureAt = captureAt
        let start = !draining
        if start { draining = true }
        stateLock.unlock()
        guard start else { return }
        encodeQueue.async { [weak self] in self?.drainFrames() }
    }

    private func drainFrames() {
        while true {
            stateLock.lock()
            guard let next = pendingFrame else {
                draining = false
                stateLock.unlock()
                return
            }
            pendingFrame = nil
            let generation = pendingGeneration
            let captureAt = pendingCaptureAt
            pendingCaptureAt = 0
            stateLock.unlock()
            pipeline(next, generation: generation, captureAt: captureAt)
        }
    }

    /// Keeps the stream alive on a still screen. Capture stalls are left to
    /// ScreenCaptureKit's delegate and to a client reconnect; restarting
    /// capture on a timer turned a still screen into a restart loop.
    private func heartbeatTick() {
        stateLock.lock()
        let active = configured && running
        let generation = captureGeneration
        let sinceEncode = Date().timeIntervalSince(lastEncodeAt)
        stateLock.unlock()
        guard active, currentSender() != nil else { return }
        if sinceEncode >= heartbeatInterval, let buffer = source?.latestFrame() {
            pipeline(buffer, generation: generation, captureAt: DispatchTime.now().uptimeNanoseconds)
        }
    }

    private func pipeline(_ buffer: CVPixelBuffer, generation: UInt64, captureAt: UInt64) {
        stateLock.lock()
        let active = configured && captureGeneration == generation
        let currentSettings = settings
        let currentEncoder = encoder
        let targetFps = congestion.targetFrameRate(configured: currentSettings.frameRate,
                                                   adaptive: currentSettings.adaptive)
        stateLock.unlock()
        guard active, currentSender() != nil, let currentEncoder else { return }
        let keyframePending = currentEncoder.keyframePending
        pacer?.retune(frameRate: Double(targetFps))

        // A wire more than a frame interval behind cannot take another picture:
        // it would reach the far end after a fresher one had already replaced
        // it. That, and not "a frame is on the wire", is the case that skips,
        // and it skips here, before the encoder touches the picture: the
        // encoder advances its references whether or not the bytes reach the
        // socket, so a frame encoded and then dropped would leave the client
        // decoding against a picture it never had - which costs a keyframe and
        // a round trip, the exact cost the pacer exists to remove. Skipping the
        // capture instead leaves the chain intact and the next picture is the
        // freshest one.
        // Never queue a second keyframe behind a keyframe that is still being
        // spread. A small delta spread should not delay a recovery keyframe,
        // though: the keyframe can queue behind that delta's remaining wire time.
        if let pacer, pacer.isBusy, !keyframePending || pacer.hasPendingKeyframe {
            stateLock.lock(); framesSkipped += 1; skippedBusy += 1; stateLock.unlock()
            return
        }

        let nowMicros = DispatchTime.now().uptimeNanoseconds / 1000
        let interval = UInt64(1_000_000 / max(1, targetFps))
        // Two milliseconds of slack. Without it, a frame delivered a hair early
        // was dropped and the next one arrived a hair late, which removes
        // frames from otherwise steady motion and reads as judder.
        let slack = interval > 2000 ? interval - 2000 : interval / 2
        if !keyframePending, lastEncodeMicros != 0, nowMicros &- lastEncodeMicros < slack {
            stateLock.lock(); framesSkipped += 1; skippedCadence += 1; stateLock.unlock()
            return
        }
        // Capture marks unchanged frames as idle and they are dropped there,
        // but that is not dependable: a blinking caret or a clock is enough for
        // every frame to count as new, and then a still screen is encoded sixty
        // times a second for nothing. Two checks cost less than one encode.
        // Unchanged frames are dropped, but not for ever: the client has to be
        // able to tell "nothing has changed" from "the video path is dead", and
        // the only way it can is if the host keeps sending at a known floor. One
        // frame a second is the floor.
        let changed = lumaDetector.differs(buffer: buffer)
        let sinceLast = Date().timeIntervalSince(lastEncodeAt)
        if !keyframePending, !changed, sinceLast < heartbeatInterval {
            stateLock.lock(); framesSkipped += 1; skippedIdentical += 1; stateLock.unlock()
            return
        }
        lastEncodeAt = Date()

        lastEncodeMicros = nowMicros
        do {
            let convertStart = DispatchTime.now().uptimeNanoseconds
            let captureToEncodeMs = captureAt > 0 && convertStart > captureAt
                ? Double(convertStart &- captureAt) / 1000 : 0
            let converted = try converter.convert(buffer)
            let convertEnd = DispatchTime.now().uptimeNanoseconds
            guard let frame = I420Frame(converted) else { return }
            defer { frame.unlock() }

            let encodeStart = DispatchTime.now().uptimeNanoseconds
            let packets = try currentEncoder.encode(frame: frame)
            let encodeEnd = DispatchTime.now().uptimeNanoseconds
            // What the encoder produced, not what a counter predicts: the two
            // disagree as soon as a frame is dropped, and then the doubled
            // parity lands on delta frames while the real keyframe gets none.
            let keyframe = currentEncoder.lastPacketWasKeyframe
            let stamp = DispatchTime.now().uptimeNanoseconds / 1000
            let sender = currentSender()
            guard !packets.isEmpty else { return }
            let queuedAt = DispatchTime.now().uptimeNanoseconds
            let timing = HostFrameTiming(captureAt: captureAt,
                                         captureToEncodeMs: captureToEncodeMs,
                                         convertMs: Double(convertEnd &- convertStart) / 1000,
                                         encodeMs: Double(encodeEnd &- encodeStart) / 1000,
                                         queuedAt: queuedAt)
            var tag: UInt64 = 0
            stateLock.lock()
            if pacer != nil, sender != nil {
                latencyTag &+= 1
                tag = latencyTag
                frameTimings[tag] = timing
            }
            stateLock.unlock()
            for packet in packets {
                // What the link measured, per frame. The keyframe's extra is
                // carried by the controller rather than by a doubling here,
                // where it could not be reasoned about with the rest.
                stateLock.lock()
                let parity = congestion.overhead(keyframe: keyframe)
                stateLock.unlock()
                let fragments = VideoFragmenter.fragments(for: packet,
                                                          frameIndex: frameIndex,
                                                          timestampMicros: stamp,
                                                          keyframe: keyframe,
                                                          mtu: currentSettings.packetSize,
                                                          parityOverhead: parity)
                // Price the parity this frame actually carries, not the
                // nominal ratio: ceil/min-1 rounding and the block split make
                // the two differ, and the pacer was budgeting for the wrong
                // wire rate on every frame.
                let parityPackets = fragments.filter { $0.isParity }.count
                let dataPackets = fragments.count - parityPackets
                let actualOverhead = dataPackets > 0 ? Double(parityPackets) / Double(dataPackets) : 0
                pacer?.retune(parity: actualOverhead)
                // Every frame goes through the pacer, keyframes included.
                // A keyframe is exempt nowhere: being "already a burst" is the
                // reason it needs shaping rather than the reason it does not.
                // A frame that fits the allowance leaves at once, so an
                // ordinary frame never waits; one that does not is spread over
                // its own wire time by the pacer's thread, and the encode queue
                // is not held while that runs.
                if let pacer, let sender {
                    pacer.send(fragments, through: sender, tag: tag)
                } else if let sender {
                    // No profile to pace against: the frame goes as it is, and
                    // the readout is counted here because there is no pacer to
                    // count it.
                    let sent = sender.send(fragments)
                    let sentAt = DispatchTime.now().uptimeNanoseconds
                    stateLock.lock()
                    packetsSent += sent.packets
                    bytesSent += sent.bytes
                    latencyWindow.add(timing, firstSentAt: sentAt, finishedAt: sentAt)
                    stateLock.unlock()
                }
                // Otherwise packetsSent and bytesSent are counted by the pacer
                // as each datagram actually leaves, so the readout is what left
                // rather than what was handed over.
            }
            frameIndex &+= 1
            stateLock.lock()
            framesSent += 1
            windowFrames += 1
            stateLock.unlock()
        } catch {
            NSLog("dz: encode failed: %@", "\(error)")
        }
    }

    func stop() {
        stateLock.lock()
        running = false
        // Retire any capture start still in flight so it cannot mark the
        // stopped session configured or leave a stream running.
        captureGeneration &+= 1
        // A retry that fired now would start capture for a session that is
        // going away.
        captureRetry?.cancel()
        captureRetry = nil
        stateLock.unlock()
        if let displayObserver {
            NotificationCenter.default.removeObserver(displayObserver)
            self.displayObserver = nil
        }
        displayChangeWork?.cancel()
        displayChangeWork = nil
        clipboard.stop()
        statsTimer?.cancel()
        statsTimer = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        injector.reset()
        encodeQueue.sync {
            audioSource?.stop()
            audioSource = nil
            source?.stop()
            source = nil
            pointerLocked = false
            pacer?.cancel()
            stateLock.lock(); frameTimings.removeAll(); stateLock.unlock()
            // Tell the encoder the stream is over before releasing it, or it
            // deinits with a picture outstanding and complains.
            if let encoder { for packet in (try? encoder.finish()) ?? [] { _ = packet } }
            encoder = nil
        }
        audioQueue.sync {
            self.stateLock.lock(); self.audioPipe = nil; self.stateLock.unlock()
            self.audioBlock.reset()
        }
        senderLock.lock()
        sender = nil
        peerAddress = nil
        audioSender?.close()
        audioSender = nil
        audioSenderPort = 0
        clipboardSender?.close()
        clipboardSender = nil
        clipboardSenderPort = 0
        senderLock.unlock()
        control?.close()
    }

    deinit {
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
    }
}

/// Holds input for one run-loop turn and drops pointer moves a newer one has
/// replaced.
///
/// A mouse move is only worth sending if it is still the newest position when
/// it leaves: at display rate they are most of the control channel, and the
/// ones in between describe somewhere the pointer already left.
final class InputCoalescer {
    var send: ((InputEvent) -> Void)?
    private var pending: [InputEvent] = []
    private var scheduled = false

    func submit(_ event: InputEvent) {
        let continues = event.kind == .mouseMove || event.kind == .mouseDrag
        if continues, let last = pending.last, last.kind == event.kind,
           last.code == event.code, last.pointerConfined == event.pointerConfined {
            let relative = event.pointerConfined
            if relative {
                // Relative motion is a sum of deltas; replacing the last event
                // would throw away every movement before the newest one. The
                // confined pointer keeps the newest position and sums deltas.
                var merged = event
                merged.dx = last.dx + event.dx
                merged.dy = last.dy + event.dy
                pending[pending.count - 1] = merged
            } else {
                pending[pending.count - 1] = event
            }
        } else {
            pending.append(event)
        }
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    private func flush() {
        scheduled = false
        let events = pending
        pending.removeAll(keepingCapacity: true)
        for event in events {
            if event.pointerConfined,
               event.kind == .mouseMove || event.kind == .mouseDrag,
               abs(event.dx) > 8_000 || abs(event.dy) > 8_000 {
                var remainingX = event.dx
                var remainingY = event.dy
                while abs(remainingX) > 0.001 || abs(remainingY) > 0.001 {
                    var piece = event
                    piece.dx = max(-8_000, min(8_000, remainingX))
                    piece.dy = max(-8_000, min(8_000, remainingY))
                    remainingX -= piece.dx
                    remainingY -= piece.dy
                    send?(piece)
                }
            } else {
                send?(event)
            }
        }
    }
}

// MARK: - Client

/// The one frame waiting for the main thread, with the clock it arrived on.
///
/// The buffer and its trace travel together: a frame that a newer one replaces
/// used to leave nothing behind at all, which is why the readout could not tell
/// a drawn frame from a decoded one.
private struct PendingDisplay {
    let buffer: CVPixelBuffer
    let seq: UInt64
}

final class ClientSession {
    private var requestedSettings: StreamSettings
    private var effectiveSettings: StreamSettings?
    private let decoder: AV1Decoder
    private let receiver: VideoReceiver
    /// The port this client's audio socket bound, so the host can be told where
    /// to send. Unused when the bind failed.
    private let audioPort: UInt16
    /// The clipboard's own connection: the port this client listens on, and the
    /// socket itself once the host opens it. Nil when the port would not bind,
    /// which leaves the clipboard on the control stream where it was.
    private let clipboardPort: UInt16
    private let clipboardStream: ClipboardStream?
    private var assembler: FrameAssembler
    private let control: ControlChannel
    /// Called once when the control channel dies, so SessionController can
    /// rebuild the session instead of leaving a dead client on screen.
    var onDisconnect: (() -> Void)?
    private var disconnectNotified = false
    /// A control EOF that arrives before `start()` marks the session live.
    private var disconnectPending = false
    private let receiveQueue = DispatchQueue(label: "dz.receive", qos: .userInteractive)
    private let display = try? DisplayConverter()
    private let clipboard: ClipboardSync
    private let coalescer = InputCoalescer()
    private let audioDecoder = try? OpusDecoder()
    private let audioPlayer = AudioPlayer()
    /// The audio path: its own socket, and the buffer that puts datagrams back
    /// in order. Nil when the port could not be bound, which simply means this
    /// client keeps its audio on the control stream.
    private let audioReceiver: AudioReceiver?
    private let audioPlayout: AudioPlayout
    /// Decoding is serialised here whichever path a frame arrived on, so the
    /// codec is only ever touched from one thread.
    private let audioQueue = DispatchQueue(label: "dz.audio.decode", qos: .userInteractive)
    private let loopFinished = DispatchSemaphore(value: 0)
    private var loopRunning = false
    private let audioLoopFinished = DispatchSemaphore(value: 0)
    private var audioLoopRunning = false
    /// When a whole frame last came out, used to notice a stall.
    private var lastFrameAt = Date()
    private var linkReportTimer: DispatchSourceTimer?
    /// Last counters sent to the host.
    private var reportedCounters: (received: Int, dataReceived: Int, recovered: Int, dropped: Int,
                                    malformed: Int, resets: Int, erased: Int, released: Int, gated: Int)?
    /// Last presentation counters sent to the host: frames the client
    /// coalesced and frames the display actually presented.
    private var reportedFrames: (coalesced: Int, presented: Int)?
    /// Last audio counters sent, the same delta-from-zero shape. They are what
    /// tells the host its datagrams are arriving, so a host-side heartbeat
    /// cannot be drawn from a report that is missing them.
    private var reportedAudio: (received: Int, recovered: Int, underruns: Int, late: Int)?
    /// The last second the client logged its audio counters, so a steady second
    /// of trouble does not become fifty lines.
    private var lastAudioLog = 0

    /// The frame waiting for the main thread, and whether a dispatch is out.
    private var pendingDisplay: PendingDisplay?
    private var displayDispatchPending = false
    /// The picture size the host last reported. Frames of another size are
    /// still in flight from before a switch for a moment; dropping them avoids
    /// resizing the window back to the old shape. If a mismatch persists past
    /// the switch window, the frames themselves are the new truth (a host that
    /// changed shape without reporting it) and are adopted.
    private var expectedVideoSize: (width: Int, height: Int)?
    private var expectedSizeSetAt = Date.distantPast
    private let hostStateReady = DispatchSemaphore(value: 0)
    private var sawHostState = false
    private var readingStarted = false
    /// The per-frame clock: the newest 256 frames, by `seq`. A ring rather than
    /// a growing array, because a session runs for hours and this is an
    /// instrument, not a log. Written from the decode queue and from the
    /// layer's presentation callback, read from the readout's queue, so it sits
    /// behind stateLock like the counters beside it.
    private var traceRing = [FrameTrace](repeating: FrameTrace(), count: 256)
    private var traceSeq: UInt64 = 0
    /// Work the receive loop must do itself, since it owns the assembler.
    private var pendingAssemblerAge: Double?
    private var pendingReset = false
    /// When the adaptive gap/delta bounds were last recomputed. The receive
    /// loop owns both the clock and the assembler; RTT samples arrive twice a
    /// second, so four updates a second is enough and avoids taking stateLock
    /// on every datagram.
    private var lastTimeoutUpdateMicros: UInt64 = 0
    private var nextRecoveryAt = Date.distantPast
    private var recoveryBackoff: TimeInterval = 0.4
    private(set) var videoResets = 0
    /// Frames decoded in the last second: what arrived, not what was drawn.
    private(set) var receivedFps: Double = 0
    private var framesAtLastSecond = 0
    private var lastSecondAt = Date()
    private var latencyLogTick = 0
    /// Frames the display actually showed in the last second: the one the eye
    /// sees, as distinct from the decoded rate beside it.
    private(set) var presentedFps: Double = 0
    /// How many of the last second's decoded frames were coalesced away.
    private(set) var coalescedFps: Double = 0
    private var presentedAtLastSecond = 0
    private var coalescedAtLastSecond = 0
    /// Frames discarded because the picture they reference never arrived.
    private(set) var gatedFrames = 0
    /// Last gap count seen from the assembler, so a new gap arms the gate.
    private var seenGaps = 0
    /// True until a keyframe has been decoded after the last gap.
    private var awaitingKeyframe = true
    /// When the gate closed, for the watchdog that gives up on a keyframe.
    private var awaitingSince: Date?
    /// When the last keyframe request went out, so recovery waits for the
    /// answer instead of resetting a keyframe that is still on the wire.
    private var keyframeRequestedAt: Date?
    private var nextKeyframeRequestAt = Date.distantPast
    /// The receive-side counters, for the panel: what the link actually did.
    /// The assembler is owned by the receive loop, so it copies its counters
    /// here under stateLock; readers never touch the assembler.
    private var linkSnapshot = (received: 0, dataReceived: 0, recovered: 0, dropped: 0,
                                malformed: 0, erased: 0, released: 0, gated: 0, gaps: 0)
    var linkCounters: (dropped: Int, recovered: Int, gated: Int, gaps: Int,
                       dataReceived: Int, erased: Int) {
        stateLock.lock(); defer { stateLock.unlock() }
        return (linkSnapshot.dropped, linkSnapshot.recovered,
                linkSnapshot.gated, linkSnapshot.gaps,
                linkSnapshot.dataReceived, linkSnapshot.erased)
    }

    /// Called on the receive loop after it changes the assembler.
    private func captureLinkSnapshot() {
        stateLock.lock()
        linkSnapshot.received = assembler.received
        linkSnapshot.dataReceived = assembler.dataReceived
        linkSnapshot.recovered = assembler.recovered
        linkSnapshot.dropped = assembler.dropped + gatedFrames
        linkSnapshot.malformed = assembler.malformed
        linkSnapshot.erased = assembler.erased
        linkSnapshot.released = assembler.released
        linkSnapshot.gated = gatedFrames + assembler.gated
        linkSnapshot.gaps = assembler.gaps
        stateLock.unlock()
    }
    private var lastExpireMicros: UInt64 = 0
    /// The measured round trip. Written from the control channel's own thread
    /// and read from the receive loop, so it sits behind stateLock like
    /// everything else both of them touch.
    private var rtt = RttEstimator()
    private var pingSeq: UInt32 = 0
    private var rttTimer: DispatchSourceTimer?

    let view: StreamView
    private var running = false
    private let stateLock = NSLock()

    /// Frames decoded and converted for display. This is the liveness figure -
    /// the picture is being built whether or not the layer ends up showing it.
    /// It is NOT the rate on screen, which is `framesPresented`.
    private(set) var framesDecoded = 0
    /// Frames the layer says it presented, counted from the display's own
    /// callback. A frame that was decoded and then replaced before it was drawn
    /// never appears here.
    private(set) var framesPresented = 0
    /// Decoded frames that never reached the layer because a newer one took
    /// their place: in the single display slot above, or in the view's own slot
    /// when a draw was skipped. `framesShown` used to count these as shown.
    private(set) var framesCoalesced = 0
    private(set) var framesDropped = 0
    private(set) var packetsReceived = 0
    private(set) var hostStats: SessionStats?
    private(set) var hostState: HostSessionState?
    var onStateChange: (() -> Void)?

    var currentSettings: StreamSettings {
        stateLock.lock(); defer { stateLock.unlock() }
        return effectiveSettings ?? requestedSettings
    }

    /// The measured round trip, for the panel: smoothed, the worst of the
    /// recent samples, and how many there have been.
    var rttMs: Double { stateLock.lock(); defer { stateLock.unlock() }; return rtt.currentMs }
    var rttPeakMs: Double { stateLock.lock(); defer { stateLock.unlock() }; return rtt.maxMs }
    var rttSamples: Int { stateLock.lock(); defer { stateLock.unlock() }; return rtt.samples }

    /// Connects, then builds the session. The connect may block, so callers
    /// that care about the interface use the channel form below instead.
    convenience init(settings: StreamSettings,
                     host: String,
                     videoPort: UInt16 = 47900,
                     controlPort: UInt16 = 47901,
                     audioPort: UInt16 = 47902,
                     clipboardPort: UInt16 = 47903) throws {
        let channel = try ControlChannel(host: host, port: controlPort)
        try self.init(settings: settings, channel: channel, videoPort: videoPort,
                      audioPort: audioPort, clipboardPort: clipboardPort)
    }

    /// Must be constructed on the main thread: the view is AppKit.
    init(settings: StreamSettings,
         channel: ControlChannel,
         videoPort: UInt16 = 47900,
         audioPort: UInt16 = 47902,
         clipboardPort: UInt16 = 47903) throws {
        self.requestedSettings = try settings.validated()
        // Near the other Mac, Apple's Universal Clipboard already synchronises
        // this pasteboard. Do not run dz's second automatic writer there; on
        // the remote tailnet/Internet path keep clipboard sync on. The local
        // decision is final: a nearby client neither exports local copies nor
        // applies remote clips, so a host cannot overwrite its pasteboard.
        let nearPeer = channel.remoteIPv4.map(NetworkAddress.isLocalNetworkIPv4) ?? false
        self.clipboard = ClipboardSync(automatic: !nearPeer)
        self.decoder = try AV1Decoder()
        self.receiver = try VideoReceiver(port: videoPort)
        // A port that will not bind is not a reason to lose the session: the
        // client just never advertises it and audio keeps arriving on the
        // control stream, which is where it was before this path existed.
        self.audioPort = audioPort
        self.audioReceiver = try? AudioReceiver(port: audioPort)
        // The same shape as the audio socket, and for the same reason: a port
        // that will not bind costs the session nothing. The client just never
        // offers it, and a paste keeps arriving on the control stream.
        self.clipboardPort = clipboardPort
        self.clipboardStream = try? ClipboardStream.listen(port: clipboardPort)
        self.audioPlayout = AudioPlayout(maxAgeSeconds: Self.audioAge(),
                                         emitConcealmentMarkers: true)
        self.assembler = FrameAssembler(maxAgeSeconds: Self.videoAge(for: self.requestedSettings))
        self.control = channel
        self.view = StreamView(frame: NSRect(x: 0, y: 0, width: self.requestedSettings.width,
                                             height: self.requestedSettings.height))
        channel.onDisconnect = { [weak self] in self?.handleControlDisconnect() }

        view.onInput = { [weak self] event in
            self?.coalescer.submit(event)
        }
        // The view is the only thing that knows whether a frame reached the
        // display, so both outcomes are counted where they happen rather than
        // inferred from what was decoded.
        view.onPresented = { [weak self] trace in self?.notePresented(trace) }
        view.onSuperseded = { [weak self] trace in self?.noteSuperseded(trace) }
        coalescer.send = { [weak self] event in self?.sendInput(event) }
        control.onMessage = { [weak self] message in
            guard let self else { return }
            switch message {
            case .stats(let stats):
                self.stateLock.lock(); self.hostStats = stats; self.stateLock.unlock()
                self.notifyChanged()
            case .hostState(let state):
                self.acceptHostState(state)
            case .clipboard(let payload):
                self.clipboard.apply(payload)
            case .audio(let packet):
                // The control stream still carries audio when the peer is older
                // than this path, or when its socket would not bind. Those
                // frames are already in order and have no parity to rebuild.
                self.playAudioFrame(packet)
            case .pong(let probe):
                self.acceptRoundTrip(probe)
            case .input, .configure, .requestKeyframe, .link, .display, .capabilities, .ping, .pointerCapture, .hostAction:
                break
            }
        }
        // Applied whichever connection it arrives on: the peer may be on the
        // control stream, may have just moved, or may be moving back.
        clipboardStream?.onPayload = { [weak self] payload in self?.clipboard.apply(payload) }
        clipboard.onCopy = { [weak self] payload in self?.sendClipboard(payload) }
        clipboard.start()
        startLinkReport()
    }

    /// Asks the host for a round trip twice a second, once it says it answers.
    ///
    /// The interval is fixed rather than backed off: what the stall timer needs
    /// is an estimate of a link that is working, and forty bytes on a channel
    /// that already carries fifty audio messages a second is not what makes a
    /// link noisy. A host from before this existed never advertises it, and a
    /// message a peer cannot read is a message it drops, so the probe would be
    /// spent on nothing.
    private func startRoundTripProbe() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dz.rtt"))
        timer.schedule(deadline: .now() + 0.25, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let answers = self.hostState?.rtt == true
            self.pingSeq &+= 1
            let probe = RttProbe(seq: self.pingSeq,
                                 clientMicros: DispatchTime.now().uptimeNanoseconds / 1000)
            self.stateLock.unlock()
            guard answers else { return }
            _ = self.control.send(ping: probe)
        }
        timer.resume()
        rttTimer = timer
    }

    /// The echo, timed against the stamp the client wrote: one clock, two
    /// readings of it, which is the whole difference from what this replaced.
    private func acceptRoundTrip(_ probe: RttProbe) {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        guard now > probe.clientMicros else { return }
        let milliseconds = Double(now - probe.clientMicros) / 1000
        stateLock.lock()
        rtt.record(milliseconds)
        stateLock.unlock()
    }

    /// Once a second, reports what arrived so the host can size its parity.
    ///
    /// The counters wrap in their deltas, so the report is an increment from a
    /// known zero, and a lost report costs one second of data at most. It is
    /// forty bytes a second on a path whose alternative is losing a frame.
    private func startLinkReport() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dz.link.report"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.sendLinkReport() }
        timer.resume()
        linkReportTimer = timer
    }

    /// Runs on the report timer. The receive loop copies the assembler's
    /// counters into linkSnapshot under stateLock, so this never touches the
    /// assembler while the receive loop is mutating it.
    private func sendLinkReport() {
        stateLock.lock()
        let alive = running
        let snapshot = linkSnapshot
        let resets = videoResets
        let hostStats = hostStats
        let coalesced = framesCoalesced
        let presented = framesPresented
        stateLock.unlock()
        guard alive else { return }
        let received = snapshot.received
        let dataReceived = snapshot.dataReceived
        let recovered = snapshot.recovered
        let dropped = snapshot.dropped
        let malformed = snapshot.malformed
        let erased = snapshot.erased
        let released = snapshot.released
        // The audio path's counters, taken on the same tick. The host has
        // no other way to learn that a datagram reached this end, and the
        // numbers themselves are what a person needs to see when the path
        // is bad: how many frames were rebuilt, given up on, and arrived too
        // late to use.
        let audio = audioPlayout.stats
        // Both sets of counters start at zero when the session does, so the
        // first window's delta is the totals themselves and the first report
        // is a measurement like every other one. Swallowing it left the host
        // with no audio number at all for the second after it opened the
        // socket, and its liveness window - which is one second long - read
        // that second as a stall and closed a socket that had dropped
        // nothing.
        let gated = snapshot.gated
        let last = reportedCounters ?? (received: 0, dataReceived: 0, recovered: 0, dropped: 0,
                                        malformed: 0, resets: 0, erased: 0, released: 0, gated: 0)
        let lastAudio = reportedAudio ?? (received: 0, recovered: 0, underruns: 0, late: 0)
        reportedAudio = (audio.received, audio.recovered, audio.underruns, audio.late)
        reportedCounters = (received, dataReceived, recovered, dropped, malformed, resets, erased, released, gated)
        let lastFrames = reportedFrames ?? (coalesced: 0, presented: 0)
        reportedFrames = (coalesced, presented)
        // A rebuild replaces the assembler, so its counters restart at
        // zero. Subtracting across that turns into four billion frames
        // dropped and slams parity to the ceiling.
        func delta(_ now: Int, _ before: Int) -> UInt32 {
            now >= before ? UInt32(truncatingIfNeeded: now - before) : 0
        }
        var report = LinkReport(received: delta(received, last.received),
                                recovered: delta(recovered, last.recovered),
                                dropped: delta(dropped, last.dropped),
                                malformed: delta(malformed, last.malformed),
                                resets: delta(resets, last.resets))
        report.erased = delta(erased, last.erased)
        report.dataReceived = delta(dataReceived, last.dataReceived)
        report.released = delta(released, last.released)
        report.audio = delta(audio.received, lastAudio.received)
        report.audioRecovered = delta(audio.recovered, lastAudio.recovered)
        report.audioUnderruns = delta(audio.underruns, lastAudio.underruns)
        report.audioLate = delta(audio.late, lastAudio.late)
        report.coalesced = delta(coalesced, lastFrames.coalesced)
        report.presented = delta(presented, lastFrames.presented)
        report.gated = delta(gated, last.gated)
        // A report is only meaningful once the host has told us what it is
        // sending; before that there is nothing to compare it against.
        if hostStats != nil { _ = control.send(link: report) }
        // The audio path's own report to this side: nothing else on this end
        // reads the playout's counters, and a silent session used to leave
        // no trace of why. One line every five seconds, and only while the
        // path is doing something worth reporting.
        if audio.received > 0, audio.underruns + audio.recovered + audio.late > 0 {
            let second = Int(Date().timeIntervalSince1970)
            if second % 5 == 0, second != lastAudioLog {
                lastAudioLog = second
                NSLog("dz: audio received=%d delivered=%d repaired=%d underruns=%d late=%d",
                      Int32(truncatingIfNeeded: audio.received),
                      Int32(truncatingIfNeeded: audio.delivered),
                      Int32(truncatingIfNeeded: audio.recovered),
                      Int32(truncatingIfNeeded: audio.underruns),
                      Int32(truncatingIfNeeded: audio.late))
            }
        }
    }

    /// Decodes one Opus frame and plays it. An empty frame is the playout's
    /// ordered marker for a known loss: run opus PLC for exactly that slot so
    /// later real frames still line up in time.
    private func playAudioFrame(_ packet: Data) {
        audioQueue.async { [weak self] in
            guard let self, let decoder = self.audioDecoder else { return }
            let samples = packet.isEmpty ? try? decoder.conceal() : try? decoder.decode(packet)
            guard let samples else { return }
            self.audioPlayer.play(samples)
        }
    }

    /// Reads the audio socket until the session stops.
    ///
    /// The timeout is what lets this notice a stopped session without a second
    /// thread to wake it, and it is also the only thing that runs the buffer's
    /// expiry: a block the stream never finished has to be given up on, or the
    /// frames behind it wait for ever.
    private func audioReceiveLoop() {
        guard let audioReceiver else { return }
        while true {
            stateLock.lock(); let alive = running; stateLock.unlock()
            guard alive else { break }
            if let packet = audioReceiver.receive(timeout: 0.1) {
                for frame in audioPlayout.ingest(packet) { playAudioFrame(frame) }
            } else {
                for frame in audioPlayout.expire() { playAudioFrame(frame) }
            }
        }
    }

    /// What the audio path has done, for the log and for the gate: frames
    /// delivered, frames parity rebuilt, and frames the buffer gave up on.
    var audioPath: AudioPlayoutStats { audioPlayout.stats }

    /// Tells the host whether the client is in locked pointer mode, so the
    /// host includes its own cursor in the stream only while locked.
    func setPointerLocked(_ locked: Bool) {
        _ = control.send(pointerCapture: locked)
    }

    /// Sends one event, packed once the host has said it reads the format.
    func sendHostAction(_ action: HostAction) {
        _ = control.send(hostAction: action)
    }

    private func sendInput(_ event: InputEvent) {
        stateLock.lock()
        let packed = hostState?.binaryInput == true
        stateLock.unlock()
        if packed { _ = control.sendPacked(event) } else { _ = control.send(event) }
    }

    /// Reassembly is not presentation. A frame's fragments can legitimately
    /// take longer than a few frame intervals to cross a jittery link, and a
    /// keyframe takes much longer still; expiring on the jitter-buffer
    /// interval turned normal jitter into packet loss and a keyframe loop.
    private static func videoAge(for settings: StreamSettings) -> Double {
        min(5.0, max(1.5, Double(settings.jitterFrames) / Double(max(1, settings.frameRate)) * 2))
    }

    /// How long a missing frame may still be in flight on this link.
    ///
    /// The old 750 ms constant was wrong at both ends: on a 7 ms local link it
    /// held every later frame for half a second after one loss, and on a
    /// high-jitter path it could still give up too early. A stable high round
    /// trip is not reordering, so the window follows measured jitter with only
    /// a small bounded RTT allowance; recovery separately waits the full RTT
    /// for the keyframe it asks for. One and a half frame intervals is the
    /// floor so ordinary frame pacing is never mistaken for loss. Incomplete
    /// deltas get a little more than a gap, and the whole bound is capped by
    /// the keyframe age so recovery can still make progress.
    private func adaptiveTimeouts() -> (gap: Double, delta: Double) {
        stateLock.lock()
        let settings = effectiveSettings ?? requestedSettings
        let hasSample = rtt.hasSample
        let rttMs = rtt.currentMs
        let jitterMs = rtt.jitterMs
        let reportedFps = hostStats?.targetFps ?? 0
        stateLock.unlock()
        // The host may have lowered its adaptive frame rate below the
        // configured ceiling; size the floor against what it is actually
        // sending, never above the configured rate.
        let frameRate = reportedFps > 0 ? min(settings.frameRate, reportedFps) : settings.frameRate
        let frameInterval = 1.0 / Double(max(1, frameRate))
        // Reordering is a variation in delay, so jitter carries the window; a
        // small, bounded RTT term covers asymmetric paths without letting a
        // stable 500 ms link hold every later frame for half a second. The
        // full RTT is still what recovery waits for when it asks for a new
        // keyframe.
        let measured = hasSample
            ? (jitterMs * 2 + min(rttMs, 200) * 0.1) / 1000.0 : 0
        let gap = min(1.25, max(frameInterval * 1.5, measured))
        let delta = min(1.5, max(frameInterval * 2.0, gap * 1.5))
        return (gap, delta)
    }

    /// Recomputes the assembler's link-derived timeouts, at most four times a
    /// second. Runs on the receive queue, which owns the assembler.
    private func applyAdaptiveTimeouts() {
        let now = DispatchTime.now().uptimeNanoseconds / 1000
        guard lastTimeoutUpdateMicros == 0
            || now &- lastTimeoutUpdateMicros > 250_000 else { return }
        lastTimeoutUpdateMicros = now
        let timeouts = adaptiveTimeouts()
        assembler.updateTimeouts(gapSeconds: timeouts.gap, deltaSeconds: timeouts.delta)
    }

    /// Audio is its own 40 ms block stream; tying its playout lifetime to the
    /// video frame-rate/jitter setting made a low video rate hold audio for
    /// seconds. 250 ms is enough for a reordered block without adding stale
    /// sound to the queue.
    private static func audioAge() -> Double {
        0.25
    }

    /// The session's one clock for the frame path: this Mac's uptime in
    /// microseconds. `drawable.presentedTime` is reported on the same mach
    /// clock, so the arrival, decode, dispatch, main and present stamps all sit
    /// on one origin with nothing to reconcile - which is the whole point of the
    /// trace. The host's timestamps are on the host's clock and are deliberately
    /// not mixed in here.
    static func clockMicros() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1000
    }

    private func notifyChanged() {
        DispatchQueue.main.async { [weak self] in self?.onStateChange?() }
    }

    /// The control channel died or went silent. Notify once; SessionController
    /// tears the session down and reconnects with the saved address/settings.
    private func handleControlDisconnect() {
        stateLock.lock()
        guard running else {
            // The control reader starts before start() so the host's initial
            // state can size the window; an EOF in that window must still
            // reach onDisconnect once the session is live.
            disconnectPending = true
            stateLock.unlock()
            return
        }
        guard !disconnectNotified else { stateLock.unlock(); return }
        disconnectNotified = true
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.view.setStatus("Connection lost — reconnecting…")
            self?.onDisconnect?()
        }
    }

    private func acceptHostState(_ incoming: HostSessionState) {
        var state = incoming
        // A peer can send any numbers in hostState. Clamp them before they
        // reach the assembler's age arithmetic or the geometry gate.
        stateLock.lock()
        let previous = effectiveSettings
        state.settings = (try? state.settings.validated()) ?? previous ?? StreamSettings()
        let target = (width: state.settings.width, height: state.settings.height)
        let changedSize = effectiveSettings?.width != target.width
            || effectiveSettings?.height != target.height
        let changedTiming = effectiveSettings?.frameRate != state.settings.frameRate
            || effectiveSettings?.jitterFrames != state.settings.jitterFrames
        hostState = state
        effectiveSettings = state.settings
        if expectedVideoSize?.width != target.width || expectedVideoSize?.height != target.height {
            expectedVideoSize = target
            expectedSizeSetAt = Date()
            // A frame already waiting for the main thread belongs to the old
            // stream and must not paint over the switch.
            pendingDisplay = nil
        }
        if changedSize || changedTiming {
            // The receive loop owns the assembler and never returns, so a block
            // queued behind it would never run. It asks for the rebuild instead.
            pendingAssemblerAge = Self.videoAge(for: state.settings)
        }
        // At the renderer boundary too: until a picture of the announced shape
        // arrives, drop every other shape. The renderer gate updates under its
        // own lock rather than on main: a new-shape frame decoded immediately
        // after this state must not race a still-deferred main-thread update
        // and be rejected against the shape that is being replaced. The last
        // valid picture stays on screen until that replacement is handed over.
        view.expectGeometry(width: target.width, height: target.height)
        if !sawHostState {
            sawHostState = true
            hostStateReady.signal()
        }
        stateLock.unlock()
        if let error = state.error {
            DispatchQueue.main.async { [weak view] in view?.setStatus(error) }
        }
        notifyChanged()
    }

    /// Starts reading the control channel before the window exists, so the
    /// host's first state can size the window before the first frame arrives.
    func beginReading() {
        guard !readingStarted else { return }
        readingStarted = true
        control.startReading()
    }

    /// Waits for the host's first state, or returns nil if it does not arrive
    /// within the timeout. An older host that never sends state still opens a
    /// window with the saved profile.
    func waitForInitialHostState(timeout: TimeInterval) -> HostSessionState? {
        _ = hostStateReady.wait(timeout: .now() + timeout)
        stateLock.lock(); defer { stateLock.unlock() }
        return hostState
    }

    func currentHostState() -> HostSessionState? {
        stateLock.lock(); defer { stateLock.unlock() }
        return hostState
    }

    /// Sends a new profile to the host. The host replies with hostState once
    /// capture and the encoder have actually been rebuilt.
    func requestSettings(_ settings: StreamSettings) {
        do {
            let clean = try settings.validated()
            stateLock.lock()
            requestedSettings = clean
            pendingAssemblerAge = Self.videoAge(for: clean)
            stateLock.unlock()
            _ = control.send(configure: clean)
        } catch {
            DispatchQueue.main.async { [weak view] in view?.setStatus(String(describing: error)) }
        }
    }

    /// Where a copy made on this Mac goes: the clipboard's own connection when
    /// the host has opened one, the control stream otherwise.
    ///
    /// The peer on the socket is the signal, and it is a local fact rather than
    /// an inference from what the host said: this client only offers the port,
    /// the host only opens it when it is going to read it, so a peer on it means
    /// a paste has somewhere to go. A host that predates this path never opens
    /// it, and the paste goes down the control stream where every version reads
    /// it. The other end applies a paste whichever stream it arrives on, so one
    /// that races the connection opening is applied rather than lost.
    private func sendClipboard(_ payload: ClipboardPayload) {
        // What the host said it reads, not what this client can write: a host
        // from before the packed form has no such field, and the JSON form is
        // what it decodes.
        stateLock.lock()
        let packed = hostState?.readsPackedClipboard == true
        stateLock.unlock()
        if let clipboardStream, clipboardStream.isConnected,
           clipboardStream.send(payload, packed: packed, then: { [weak self] sent in
               guard !sent else { return }
               NSLog("dz: the clipboard connection did not take the paste; sending it on the control stream")
               _ = self?.control.send(clipboard: payload, packed: packed)
           }) { return }
        _ = control.send(clipboard: payload, packed: packed)
    }

    func start() {
        view.setStatus("Connecting...")
        stateLock.lock()
        running = true
        loopRunning = true
        disconnectNotified = false
        let pendingDisconnect = disconnectPending
        disconnectPending = false
        stateLock.unlock()
        beginReading()
        control.enableKeepalive()
        // What this client can read, before anything is asked of the host. The
        // audio socket and the clipboard port are offered only when they
        // actually bound, so a host that takes up either offer is sending to
        // something that is listening; the packed clipboard is offered
        // unconditionally, because it is a decoder and there is nothing for it
        // to fail to bind.
        _ = control.send(capabilities: ClientCapabilities(
            binaryClipboard: true,
            audioPort: audioReceiver == nil ? nil : audioPort,
            clipboardPort: clipboardStream == nil ? nil : clipboardPort,
            displayRefreshRate: view.window?.screen?.maximumFramesPerSecond
                ?? NSScreen.main?.maximumFramesPerSecond))
        // The clipboard's connection waits for the host here. The accept blocks,
        // so it runs on its own queue and takes whatever arrives: a payload the
        // host sends down it is applied wherever it came from.
        if let clipboardStream {
            DispatchQueue(label: "dz.clipboard.accept", qos: .utility).async { [weak self] in
                guard let self else { return }
                while true {
                    self.stateLock.lock(); let alive = self.running; self.stateLock.unlock()
                    guard alive else { return }
                    do { try clipboardStream.acceptAndRead() } catch {
                        if !alive { return }
                        usleep(100_000)
                    }
                }
            }
        }
        _ = control.send(configure: requestedSettings)
        _ = control.send(pointerCapture: view.pointerCapture == .locked)
        startRoundTripProbe()
        if pendingDisconnect { handleControlDisconnect() }
        if audioReceiver != nil {
            stateLock.lock(); audioLoopRunning = true; stateLock.unlock()
            DispatchQueue(label: "dz.audio.receive", qos: .userInteractive).async { [weak self] in
                guard let self else { return }
                self.audioReceiveLoop()
                self.stateLock.lock(); self.audioLoopRunning = false; self.stateLock.unlock()
                self.audioLoopFinished.signal()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self else { return }
            self.stateLock.lock(); let decoded = self.framesDecoded; let alive = self.running
            self.stateLock.unlock()
            if alive && decoded == 0 {
                self.stateLock.lock(); let packets = self.packetsReceived; self.stateLock.unlock()
                if packets == 0 {
                    self.view.setStatus("No video arriving. Is the other Mac sharing, and is UDP 47900 open?")
                } else {
                    self.view.setStatus("Video arriving (" + String(packets) + " packets) but nothing decoded.")
                }
            }
        }
        receiveQueue.async { [weak self] in
            self?.receiveLoop()
            self?.loopFinished.signal()
        }
    }

    private func receiveLoop() {
        while true {
            stateLock.lock(); let alive = running; stateLock.unlock()
            guard alive else { break }
            applyPendingAssemblerWork()
            applyAdaptiveTimeouts()
            guard let packet = receiver.receive(timeout: 0.2) else {
                assembler.expireStale()
                while let ready = assembler.pull() { decodeInOrder(ready) }
                syncAssemblerGap()
                captureLinkSnapshot()
                // Nothing on the video socket at all: this is the case the
                // heartbeat exists to make meaningful.
                self.considerRecovery()
                continue
            }
            // The packet's own timestamp is deliberately not read here. It is
            // the host's uptime, stamped on the host's clock, and "now" below
            // is this machine's uptime: two origins, so the difference is the
            // distance between two boot times with a transfer time somewhere
            // inside it. It used to be averaged into a latency, filtered by a
            // range check that a real pair of machines almost always failed, and
            // handed to the stall timer either as zero or as a boot offset.
            // The round trip on the control channel is the measurement; the
            // field stays on the wire untouched until something else reads it.
            let nowMicros = DispatchTime.now().uptimeNanoseconds / 1000
            stateLock.lock()
            packetsReceived += 1
            stateLock.unlock()
            decodeInOrder(assembler.ingest(packet))
            while let ready = assembler.pull() { decodeInOrder(ready) }
            syncAssemblerGap()
            captureLinkSnapshot()
            // Expiry used to happen only when no packet arrived, so on a lossy
            // link with a steady flow a frame that never completed blocked
            // every frame behind it forever. That is the retry loop that never
            // recovered until the session was restarted.
            if nowMicros &- lastExpireMicros > 100_000 {
                lastExpireMicros = nowMicros
                assembler.expireStale()
                while let ready = assembler.pull() { decodeInOrder(ready) }
                captureLinkSnapshot()
                // The stall check only needs to run on this tick: doing it per
                // packet took a lock and read the clock a thousand times a
                // second to reach the same answer.
                self.considerRecovery()
            }
        }
    }

    /// Called once a second so the readouts report rates rather than totals.
    ///
    /// Two of them, and they are different numbers: what the decoder produced
    /// and what the display showed. The readout used to report the first as if
    /// it were the second.
    func noteSecond() {
        let now = Date()
        stateLock.lock()
        let elapsed = max(0.05, now.timeIntervalSince(lastSecondAt))
        lastSecondAt = now
        let decoded = framesDecoded
        receivedFps = Double(max(0, decoded - framesAtLastSecond)) / elapsed
        framesAtLastSecond = decoded
        let presented = framesPresented
        presentedFps = Double(max(0, presented - presentedAtLastSecond)) / elapsed
        presentedAtLastSecond = presented
        let coalesced = framesCoalesced
        coalescedFps = Double(max(0, coalesced - coalescedAtLastSecond)) / elapsed
        coalescedAtLastSecond = coalesced
        let latency = latencyLocked()
        latencyLogTick += 1
        let logNow = latencyLogTick % 5 == 0 && presentedFps > 0
        stateLock.unlock()
        if logNow {
            NSLog("dz: client latency assembler %.1f ms, decode %.1f ms, dispatch %.1f ms, draw %.1f ms, present %.1f ms, glass %.1f ms",
                  latency.assemblerMs, latency.decodeMs, latency.dispatchMs,
                  latency.drawMs, latency.presentMs, latency.glassMs)
        }
    }

    /// Averages each client-side stage over the presented frames still in the
    /// trace ring. Called with stateLock held.
    private func latencyLocked() -> ClientLatency {
        var count = 0
        var assembler = 0.0, decode = 0.0, dispatch = 0.0, draw = 0.0, present = 0.0, glass = 0.0
        for trace in traceRing where trace.seq != 0 && trace.presented > 0
            && trace.handed > 0 && trace.arrival > 0 {
            let assemblerMs = Double(trace.assemblerWait) / 1000
            assembler += assemblerMs
            if trace.decodeEnd > trace.arrival {
                decode += Double(trace.decodeEnd - trace.arrival) / 1000
            }
            if trace.dispatch > 0, trace.mainRan > trace.dispatch {
                dispatch += Double(trace.mainRan - trace.dispatch) / 1000
            }
            if trace.mainRan > 0, trace.handed > trace.mainRan {
                draw += Double(trace.handed - trace.mainRan) / 1000
            }
            if trace.presented > trace.handed {
                present += Double(trace.presented - trace.handed) / 1000
            }
            if trace.presented > trace.arrival {
                glass += assemblerMs + Double(trace.presented - trace.arrival) / 1000
            } else {
                glass += assemblerMs
            }
            count += 1
        }
        guard count > 0 else { return ClientLatency() }
        let divisor = Double(count)
        return ClientLatency(assemblerMs: assembler / divisor, decodeMs: decode / divisor,
                             dispatchMs: dispatch / divisor, drawMs: draw / divisor,
                             presentMs: present / divisor, glassMs: glass / divisor)
    }

    /// The four counters as one reading, so a reader on another thread cannot
    /// see a frame in one of them and not the other: presented frames are
    /// counted by the layer while decoded ones are counted by the decoder.
    var frameCounts: (decoded: Int, presented: Int, coalesced: Int, dropped: Int) {
        stateLock.lock(); defer { stateLock.unlock() }
        return (framesDecoded, framesPresented, framesCoalesced, framesDropped)
    }

    /// One locked read of everything the panel shows for a client session.
    var liveCounters: ClientCounters {
        stateLock.lock(); defer { stateLock.unlock() }
        return ClientCounters(decoded: framesDecoded, presented: framesPresented,
                              coalesced: framesCoalesced, dropped: framesDropped,
                              packets: packetsReceived, receivedFps: receivedFps,
                              presentedFps: presentedFps, coalescedFps: coalescedFps,
                              videoResets: videoResets, latency: latencyLocked(),
                              hostStats: hostStats, hostState: hostState)
    }

    /// The clock for the frames still in the ring, oldest first. Read by the
    /// --selftest trace and available to the readout.
    var recentFrameTraces: [FrameTrace] {
        stateLock.lock(); defer { stateLock.unlock() }
        return traceRing.filter { $0.seq != 0 }.sorted { $0.seq < $1.seq }
    }

    /// The frame's ring entry, for the writer that owns `seq`. Silently does
    /// nothing once the frame has fallen out of the ring: the counters are what
    /// the readout uses, and a present that lands 256 frames late is not worth
    /// a log line.
    private func updateTrace(_ seq: UInt64, _ body: (inout FrameTrace) -> Void) {
        let index = Int(seq % UInt64(traceRing.count))
        guard traceRing[index].seq == seq else { return }
        body(&traceRing[index])
    }

    /// The layer presented a frame: the only event that proves it was shown.
    private func notePresented(_ trace: FrameTrace) {
        stateLock.lock()
        framesPresented += 1
        updateTrace(trace.seq) { entry in
            entry.displayOnMain = trace.displayOnMain
            entry.presented = trace.presented
            entry.handed = trace.handed
            entry.drawStart = trace.drawStart
            entry.mainRan = trace.mainRan
            entry.dispatch = trace.dispatch
        }
        stateLock.unlock()
    }

    /// A frame was handed to the view and replaced before it was drawn.
    private func noteSuperseded(_ trace: FrameTrace) {
        stateLock.lock()
        framesCoalesced += 1
        updateTrace(trace.seq) { $0.coalesced = true }
        stateLock.unlock()
    }

    /// How long the video path may be silent before it is treated as a stall.
    ///
    /// The floor covers the host's one-frame-a-second heartbeat with room for
    /// jitter. Above it the allowance grows with the measured round trip: a link
    /// that takes 150 ms to answer legitimately takes longer to deliver the
    /// keyframe the client just asked for, and a client that gave up before the
    /// answer arrived asked again, which is the loop this replaced. Below about
    /// half a second of round trip the term is small, which is the point - a
    /// healthy link gets the floor, not a number invented from noise.
    static func patience(rttMs: Double) -> TimeInterval {
        1.6 + min(2.0, max(0, rttMs) / 1000 * 2)
    }

    /// Asks the host for a fresh starting point, once per backoff step.
    ///
    /// Two independent paths did this, one on a decode error and one on a
    /// stall, each with its own throttle, and the stall path reset the very
    /// timestamp it measured against, so it re-fired every quarter second for
    /// ever. It also fired whenever frames simply stopped, and a still screen
    /// produces no frames by design, so the host must now report that it is
    /// encoding before a request is made.
    private func considerRecovery() {
        let now = Date()
        // A keyframe can take seconds to cross a paced link, and fragments
        // may still be arriving. Resetting while any frame is buffered throws
        // away the very keyframe the client asked for.
        let assembling = assembler.hasBufferedFrames
        stateLock.lock()
        let idle = now.timeIntervalSince(lastFrameAt)
        let due = now >= nextRecoveryAt
        let rttNow = rtt.currentMs
        let patience = Self.patience(rttMs: rttNow)
        let waitingForKeyframe = awaitingKeyframe
        let awaitingFor = awaitingSince.map { now.timeIntervalSince($0) } ?? 0
        let requestAge = keyframeRequestedAt.map { now.timeIntervalSince($0) }
        // A keyframe request gets a much longer grace period than an ordinary
        // stall: resetting it only restarts the same wait and asks for another
        // keyframe. While it is in flight, re-ask periodically without
        // discarding the assembler or decoder.
        let keyframePatience = max(8.0, patience + 5.0)
        let silent = !assembling && (waitingForKeyframe
            ? awaitingFor > keyframePatience
            : idle > patience)
        let hostFps = hostStats?.fps ?? 0
        let producing = hostFps > 0.5
        let requestAgain = waitingForKeyframe && !assembling && producing
            && (requestAge == nil || requestAge! > 2.0)
        let reset = silent && due && producing
        if reset {
            nextRecoveryAt = now.addingTimeInterval(recoveryBackoff)
            recoveryBackoff = min(recoveryBackoff * 2, 4)
            videoResets += 1
        }
        stateLock.unlock()
        if requestAgain { requestFreshFrame() }
        guard reset else { return }
        // A blank slate, not another patch on a broken sequence: forget the
        // frames that never arrived and take the next one as the start.
        DispatchQueue.main.async { [weak self] in
            self?.view.setStatus("Reconnecting video…")
        }
        stateLock.lock(); pendingReset = true; stateLock.unlock()
        requestFreshFrame(force: true)
    }

    /// Asks the host for a keyframe, throttled so repeated recovery checks do
    /// not build a queue of keyframes on the host.
    private func requestFreshFrame(force: Bool = false) {
        let now = Date()
        stateLock.lock()
        let due = force || now >= nextKeyframeRequestAt
        if due {
            nextKeyframeRequestAt = now.addingTimeInterval(1.0)
            keyframeRequestedAt = now
        }
        stateLock.unlock()
        guard due else { return }
        _ = control.sendRequestKeyframe()
    }

    /// Rebuilds or resets the assembler, on the queue that owns it.
    private func applyPendingAssemblerWork() {
        stateLock.lock()
        let newAge = pendingAssemblerAge
        pendingAssemblerAge = nil
        let reset = pendingReset
        pendingReset = false
        stateLock.unlock()
        if let newAge {
            assembler = FrameAssembler(maxAgeSeconds: newAge)
            lastTimeoutUpdateMicros = 0
            decoder.reset()
            seenGaps = 0
            awaitingKeyframe = true
            awaitingSince = Date()
            requestFreshFrame()
        } else if reset {
            assembler.reset()
            decoder.reset()
            seenGaps = 0
            awaitingKeyframe = true
            awaitingSince = Date()
        }
    }

    /// The assembler can enter the keyframe gate while dropping gated deltas
    /// and return no frame, so decodeInOrder never sees it. Arm the client's
    /// gate and ask for a keyframe here instead of waiting 1.6 s for the
    /// stall watchdog.
    private func syncAssemblerGap() {
        guard assembler.waitingForKeyframe else { return }
        stateLock.lock()
        let hadGate = awaitingKeyframe && awaitingSince != nil
        awaitingKeyframe = true
        if awaitingSince == nil { awaitingSince = Date() }
        stateLock.unlock()
        if !hadGate { requestFreshFrame() }
    }

    /// One frame, in the order the assembler released it.
    private func decodeInOrder(_ whole: Data?) {
        guard let whole else { return }
        let keyframe = assembler.lastReleasedKeyframe
        // A frame given up on breaks the chain: everything after it references
        // a picture the decoder never had, and decodes into blocks instead of
        // an error. Those frames are dropped here, not in the assembler, so
        // the stream keeps flowing and the stall timer is not fooled into
        // resetting the pipeline.
        if assembler.gaps != seenGaps {
            seenGaps = assembler.gaps
            awaitingKeyframe = true
            if awaitingSince == nil { awaitingSince = Date() }
        }
        if awaitingKeyframe {
            if !keyframe {
                stateLock.lock()
                gatedFrames += 1
                // Data is flowing, so this is not a dead stream: the stall
                // timer must not read it as one.
                lastFrameAt = Date()
                stateLock.unlock()
                requestFreshFrame()
                return
            }
            awaitingKeyframe = false
            awaitingSince = nil
        }
        let arrival = Self.clockMicros()
        let assemblerWait = assembler.lastReleasedWaitMicros
        do {
            guard let frame = try decoder.decode(whole) else { return }
            let converted = try display?.convert(frame)
            let decodeEnd = Self.clockMicros()
            if let bgra = converted {
                // One frame waits for the main thread, and a newer one replaces
                // it. Queueing a block per frame let a slow renderer build an
                // unbounded backlog of 8 MB buffers and keep the view alive
                // after the session stopped.
                let frameWidth = CVPixelBufferGetWidth(bgra)
                let frameHeight = CVPixelBufferGetHeight(bgra)
                stateLock.lock()
                let matchesExpected = expectedVideoSize.map {
                    $0.width == frameWidth && $0.height == frameHeight
                } ?? false
                if !matchesExpected {
                    // Frames from the stream before a switch can still be on
                    // the wire. They are dropped while the switch settles; if
                    // the host really changed shape without saying so, the
                    // frames become the new truth after the settle window.
                    if expectedVideoSize != nil, Date().timeIntervalSince(expectedSizeSetAt) < 1.5 {
                        stateLock.unlock()
                        return
                    }
                    expectedVideoSize = (frameWidth, frameHeight)
                    expectedSizeSetAt = Date()
                    // StreamView has its own geometry gate for CAMetalLayer.
                    // Update it here, before any main-thread hand-off can run,
                    // so the adopted frame is not rejected against the old shape.
                    // expectGeometry takes its own lock and schedules only the
                    // UI status for main; it is safe while stateLock is held.
                    view.expectGeometry(width: frameWidth, height: frameHeight)
                }
                traceSeq &+= 1
                var trace = FrameTrace()
                trace.seq = traceSeq
                trace.arrival = arrival
                trace.assemblerWait = assemblerWait
                trace.decodeEnd = decodeEnd
                // The frame in the slot is being replaced: it was decoded and
                // it will never be drawn. This is the count the readout used to
                // have no way of making.
                if let waiting = pendingDisplay {
                    framesCoalesced += 1
                    updateTrace(waiting.seq) { $0.coalesced = true }
                }
                let needsDispatch = !displayDispatchPending
                if needsDispatch { displayDispatchPending = true }
                // Stamped on the receive thread for every frame, including one
                // that replaces the pending slot while a dispatch is already
                // queued: its wait for the main thread still starts here.
                trace.dispatch = Self.clockMicros()
                let index = Int(trace.seq % UInt64(traceRing.count))
                traceRing[index] = trace
                pendingDisplay = PendingDisplay(buffer: bgra, seq: trace.seq)
                framesDecoded += 1
                lastFrameAt = Date()
                // A frame that can actually be decoded arrived.
                recoveryBackoff = 0.4
                nextRecoveryAt = .distantPast
                stateLock.unlock()
                if needsDispatch {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        // The main thread picked the frame up: the reading the
                        // receive thread cannot take for us.
                        let mainRan = Self.clockMicros()
                        self.stateLock.lock()
                        let next = self.pendingDisplay
                        self.pendingDisplay = nil
                        self.displayDispatchPending = false
                        var trace = FrameTrace()
                        var staleShape = false
                        if let next {
                            self.updateTrace(next.seq) { $0.mainRan = mainRan }
                            let index = Int(next.seq % UInt64(self.traceRing.count))
                            if self.traceRing[index].seq == next.seq { trace = self.traceRing[index] }
                            if let expected = self.expectedVideoSize {
                                staleShape = CVPixelBufferGetWidth(next.buffer) != expected.width
                                    || CVPixelBufferGetHeight(next.buffer) != expected.height
                            }
                        }
                        self.stateLock.unlock()
                        if let next, !staleShape { self.view.display(next.buffer, trace: trace) }
                    }
                }
            } else {
                NSLog("dz: could not convert a decoded frame for display")
                stateLock.lock()
                lastFrameAt = Date()
                stateLock.unlock()
            }
        } catch {
            recoverFromDecodeError()
        }
    }

    /// A refused frame means the reference chain is broken now, not when the
    /// stream later goes quiet. Reset the decoder and assembler and ask for a
    /// keyframe immediately, keeping the recovery backoff.
    private func recoverFromDecodeError() {
        decoder.reset()
        assembler.reset()
        seenGaps = 0
        awaitingKeyframe = true
        awaitingSince = Date()
        let now = Date()
        stateLock.lock()
        framesDropped += 1
        if now >= nextRecoveryAt {
            nextRecoveryAt = now.addingTimeInterval(recoveryBackoff)
            recoveryBackoff = min(recoveryBackoff * 2, 4)
            videoResets += 1
        }
        stateLock.unlock()
        requestFreshFrame()
    }

    func stop() {
        clipboard.stop()
        clipboardStream?.close()
        linkReportTimer?.cancel()
        linkReportTimer = nil
        rttTimer?.cancel()
        rttTimer = nil
        stateLock.lock()
        running = false
        disconnectNotified = true
        disconnectPending = false
        let wasRunning = loopRunning
        loopRunning = false
        let wasAudio = audioLoopRunning
        stateLock.unlock()
        control.close()
        if wasRunning { _ = loopFinished.wait(timeout: .now() + 2) }
        if wasAudio { _ = audioLoopFinished.wait(timeout: .now() + 0.5) }
        // The receive sockets hold their ports. Without this a second session in
        // the same launch cannot bind them.
        receiver.close()
        audioReceiver?.close()
        // The player was only ever started, never stopped, so the audio device
        // stayed open after every session.
        audioPlayer.stop()
    }
}
