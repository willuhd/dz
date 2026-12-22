//
//  Pacer.swift
//  dz
//
//  Shapes a frame's datagrams onto the link instead of dumping them on it.
//
//  Two questions are answered here, and they are not the same question.
//
//  How much may leave at once. A frame that fits the allowance is handed to the
//  socket in one go. The allowance is deliberately generous - several frames'
//  worth - so an ordinary frame never waits and latency stays flat. This is a
//  ceiling on bursts, not a clock, and it may not become one: pacing holds a
//  frame's spread, never its throughput.
//
//  What happens to a frame that does not fit. A keyframe is several hundred
//  datagrams at once, and it is both the frame a bottleneck discards the tail
//  of and the frame that makes the picture correct again, so losing it costs a
//  second keyframe and a round trip. Such a frame is spread across the wire
//  time its own bytes are worth, one datagram at a time, against an absolute
//  deadline per datagram so one late wakeup does not push everything after it.
//
//  The spreading runs on its own thread and that is the whole reason this
//  object is shaped the way it is. The encode queue is the only thread that can
//  feed the encoder, so wire time spent there is a stall: a 300 KB keyframe on
//  a 6 Mbps link is 400 ms of it. Here the encode queue only hands a frame
//  over - microseconds - and while the wire is more than a frame interval
//  behind, it skips the next picture *before* encoding it. Dropping an encoded
//  frame at this end would break the reference chain at the far end, which
//  costs exactly the keyframe all of this exists to save, so nothing that has
//  been encoded is ever dropped here.
//

import Foundation
import Darwin

final class Pacer {
    /// Bytes per second this stream puts on the wire: the profile, its parity
    /// and its headers. See wireRate(_:).
    private var rate: Double
    /// How much may be spent at once, before any waiting: the burst ceiling.
    private var capacity: Double
    /// Bytes of that ceiling available right now. It is the link's idle
    /// capacity and nothing else: every frame that goes out is charged its whole
    /// wire cost, and the clock credits the same cost back while the wire is
    /// carrying it. A frame that finds the balance short is spread over its wire
    /// time and leaves the balance at zero, which is the deficit being paid in
    /// time rather than in bytes.
    private var tokens: Double
    /// When the balance was last brought up to date. One clock, advanced only by
    /// the accounting: advancing it anywhere else loses the credit for whatever
    /// happened in between, which is a bucket that fills slower than the stream
    /// spends.
    private var lastNanos: UInt64
    /// When the wire will be free if nothing else is handed over. A frame that
    /// finds the wire busy starts after it, so a spread frame is paced from its
    /// own first datagram rather than from the moment it was submitted.
    private var freeNanos: UInt64
    /// One frame interval at the profile's rate. The encode gate's unit: a
    /// picture that cannot be on the wire within one of these is one the display
    /// will have replaced before it arrives.
    private var frameNanos: Double
    /// The rate with no parity in it: the profile's bitrate plus the header on
    /// every datagram. The rate above is this times the parity being sent, so a
    /// link that needs more redundancy is fed for more redundancy without the
    /// profile being re-read.
    private var base: Double
    private let lock = NSLock()
    /// Frames handed over and not finished. Anything above zero means the wire
    /// is still carrying a frame.
    private var pendingFrames = 0
    /// Incremented by cancel(). Each send captures the generation it belongs
    /// to; drains and their waits stop as soon as it no longer matches. A
    /// shared bool here was undone by the next send(), which let an old
    /// frame's drain resume sending and sleeping behind the new stream.
    private var generation: UInt64 = 0
    /// Where the spreading happens. Serial, so datagrams reach the socket in the
    /// order they were encoded even though this is a second thread.
    private let wire = DispatchQueue(label: "dz.wire", qos: .userInteractive)
    /// Longest single sleep inside the pacing loop, so a cancellation is noticed
    /// within it rather than at the end of a paced frame.
    private let slice: TimeInterval = 0.005

    /// Called with (datagrams, bytes) as they actually leave, so the readout
    /// keeps counting what left rather than what was queued.
    var onSent: ((Int, Int) -> Void)?

    init(bytesPerSecond: Double, capacity: Double, frameRate: Double = 60, parity: Double = 0) {
        self.rate = max(1, bytesPerSecond)
        self.base = max(1, bytesPerSecond) / (1 + max(0, parity))
        // The allowance is what the caller says it is. It used to be floored at
        // a whole second of the link - 750 KB on a 6 Mbps profile - which is the
        // stream's budget rather than a burst allowance, so nothing the encoder
        // produces could exceed it and the bucket never bit.
        self.capacity = max(1, capacity)
        self.tokens = self.capacity
        self.lastNanos = DispatchTime.now().uptimeNanoseconds
        self.freeNanos = self.lastNanos
        self.frameNanos = 1_000_000_000 / Double(max(1, frameRate))
    }

    /// A pacer for a profile, or nil when the profile has no bitrate to pace.
    convenience init?(settings: StreamSettings) {
        guard let wireRate = Pacer.wireRate(settings) else { return nil }
        self.init(bytesPerSecond: wireRate,
                  capacity: Pacer.capacity(settings: settings, wireRate: wireRate),
                  frameRate: Double(max(1, settings.frameRate)),
                  parity: max(0, settings.fecOverhead))
    }

    /// The burst ceiling for a profile: eight frames of the wire rate, and never
    /// less than 64 KB.
    ///
    /// Eight and not six: the ceiling has to hold more than the pictures it
    /// carries, and measured on the 720p60 stream the mean frame is 20.0 KB, so
    /// six - 84 KB on that profile - is four pictures and eight leaves an
    /// ordinary frame free after a run of large ones. Not the full second of
    /// link this used to be: 750 KB is 890 ms of the same link, which is a
    /// budget rather than a burst, and it is the burst 3f90c7b removed. The line
    /// above it is the keyframe - a 210-300 ms intra is 177-337 KB - which no
    /// allowance this side of that budget covers, and which is spread rather
    /// than covered on purpose.
    static func capacity(settings: StreamSettings, wireRate: Double) -> Double {
        let frameBytes = wireRate / Double(max(1, settings.frameRate))
        return max(64 * 1024, frameBytes * 8)
    }

    /// Bytes per second a profile actually puts on the wire.
    ///
    /// Not the encoder's bitrate: what travels is that plus the parity the frame
    /// is protected with and a header on every datagram. Pacing the encoder's
    /// number instead makes the pacer hand the link 13% less than the stream
    /// needs, so the bucket runs a deficit it can never recover and every frame
    /// ends up waiting - which is a permanent latency, and with the wire being a
    /// real thread now, a permanent frame drop. This number is the one the stream
    /// has to keep up with for a frame interval to hold a frame.
    static func wireRate(_ settings: StreamSettings) -> Double? {
        wireRate(settings, parity: max(0, settings.fecOverhead))
    }

    /// The same, at the parity the fragments are actually built with.
    ///
    /// The profile's ratio is what the profile asked for; it is not what the wire
    /// is handed once the link has been measured. Pricing the profile while
    /// sending the controller's answer leaves the balance wrong by the
    /// difference, in whichever direction the link moved: a link driven to 0.396
    /// was fed for 0.10, which is 27% less than the wire needed and compounds
    /// every frame's deficit, and on a clean link the controller wants near
    /// zero while the one-block floor still sends parity, which hid the same
    /// mismatch because the bucket was only too full.
    /// The session retunes with the controller's ratio on every link report; see
    /// acceptLinkReport.
    static func wireRate(_ settings: StreamSettings, parity: Double) -> Double? {
        guard settings.bitrate > 0, settings.frameRate > 0 else { return nil }
        let datagrams = Double(settings.packetSize)
        let payload = datagrams - Double(VideoPacket.headerSize)
        guard payload > 0 else { return nil }
        return Double(settings.bitrate) / 8
            * (1 + max(0, parity))
            * datagrams / payload
    }

    /// Applies a profile to this pacer.
    ///
    /// Retuned rather than replaced: a second pacer would pace a second frame
    /// onto the same socket at the same time and the two frames' datagrams would
    /// interleave. The frame already on the wire keeps the rate it started with;
    /// the next one uses the new one.
    func retune(settings: StreamSettings) {
        guard let wireRate = Pacer.wireRate(settings) else { return }
        apply(rate: wireRate,
              capacity: Pacer.capacity(settings: settings, wireRate: wireRate),
              frameRate: Double(max(1, settings.frameRate)),
              parity: max(0, settings.fecOverhead))
    }

    /// Applies the cadence the adaptive controller chose. The wire rate and
    /// burst ceiling do not move; only the interval that decides whether the
    /// encode gate is behind. Without this an adaptive 45 fps stream would
    /// still be judged against a 75 fps interval and skip more pictures.
    func retune(frameRate: Double) {
        lock.lock()
        frameNanos = 1_000_000_000 / Double(max(1, frameRate))
        lock.unlock()
    }

    /// Retunes the rate to the parity the fragments are actually being built
    /// with, keeping the ceiling the same number of frames wide.
    ///
    /// The ceiling is sized in frames, so it moves with the rate - by the same
    /// frames, not by the parity: a link that needs more redundancy is not a link
    /// that may be handed a bigger burst of pictures. A keyframe carries half as
    /// much parity again and is not priced separately: the stream is delta frames
    /// almost all of the time, and a keyframe's extra is the burst the spreading
    /// is for.
    func retune(parity: Double) {
        lock.lock()
        let frames = capacity / max(1, rate)
        rate = max(1, base * (1 + max(0, parity)))
        capacity = max(1, rate * frames)
        tokens = min(tokens, capacity)
        lock.unlock()
    }

    private func apply(rate: Double, capacity: Double, frameRate: Double, parity: Double) {
        lock.lock()
        self.rate = max(1, rate)
        base = max(1, rate) / (1 + max(0, parity))
        self.capacity = max(1, capacity)
        tokens = min(tokens, self.capacity)
        frameNanos = 1_000_000_000 / Double(max(1, frameRate))
        lock.unlock()
    }

    /// True while a picture captured now could not be on the wire before a
    /// fresher one replaced it.
    ///
    /// This is the encode gate's input, and what it must NOT answer is "a frame
    /// is on the wire". A frame being spread is doing its job; the question is
    /// whether the wire is more than one frame interval behind the capture
    /// cadence, which is the only case where encoding this picture costs a
    /// picture that would have been shown. Measured on the build this replaced:
    /// 29.8 skips a second of 60 captures on an unlimited loopback, where the
    /// wire was idle 61% of the time.
    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        guard pendingFrames > 0 else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        return freeNanos > now &+ UInt64(max(0, frameNanos))
    }

    /// Hands one frame to the wire, and returns.
    ///
    /// The caller is the encode queue. What is decided here is only whether the
    /// frame goes as one burst or is spread; the sending happens on the wire
    /// thread either way, so this call never waits.
    func send(_ fragments: [VideoPacket], through sender: VideoSender) {
        guard !fragments.isEmpty else { return }
        var wireBytes = 0
        for fragment in fragments { wireBytes += VideoPacket.headerSize + fragment.payload.count }

        lock.lock()
        // A send belongs to the generation current when it was handed over.
        // cancel() only invalidates work already in flight; it does not
        // disable the pacer for the next stream.
        let generation = self.generation
        let now = DispatchTime.now().uptimeNanoseconds
        refillLocked()
        let covered = tokens >= Double(wireBytes)
        // Charged either way. A burst spends the allowance now; a spread frame
        // spends the same allowance as the clock credits it back over the wire
        // time it is about to take, so the balance stays the link's idle capacity
        // and a frame's bytes are never counted twice. What is left is the
        // deficit, and the deficit is what the spreading is for - so it is
        // carried at zero rather than thrown away with the balance.
        tokens = max(0, tokens - Double(wireBytes))
        let bytesPerSecond = rate
        let start = freeNanos > now ? freeNanos : now
        // A frame that goes in one burst is off this thread at once; a spread
        // frame occupies the wire for its own bytes' worth of time, and the next
        // one handed over waits behind it.
        if !covered {
            freeNanos = start &+ UInt64(Double(wireBytes) / bytesPerSecond * 1_000_000_000)
        } else if start > freeNanos {
            freeNanos = start
        }
        pendingFrames += 1
        lock.unlock()

        wire.async { [weak self] in
            self?.drain(fragments, sender: sender, spread: !covered,
                        start: start, bytesPerSecond: bytesPerSecond,
                        generation: generation)
        }
    }

    private func drain(_ fragments: [VideoPacket], sender: VideoSender,
                       spread: Bool, start: UInt64, bytesPerSecond: Double,
                       generation: UInt64) {
        defer {
            lock.lock(); pendingFrames -= 1; lock.unlock()
        }
        var owed: TimeInterval = 0
        var sentPackets = 0
        var sentBytes = 0

        for fragment in fragments {
            let size = VideoPacket.headerSize + fragment.payload.count
            if spread {
                // The frame's k-th datagram is due k datagrams' worth of wire
                // time after the frame started: an absolute deadline, so one late
                // wakeup does not push everything after it as well.
                owed += Double(size) / bytesPerSecond
                let due = start &+ UInt64(max(0, owed) * 1_000_000_000)
                guard waitUntil(due, generation: generation) else { break }
            }
            guard isCurrent(generation) else { break }
            sender.send(fragment)
            sentPackets += 1
            sentBytes += size
        }
        if sentPackets > 0 { onSent?(sentPackets, sentBytes) }
    }

    /// Sleeps until the deadline, in slices, so a cancelled session is noticed
    /// inside one slice rather than at the end of a paced frame.
    private func waitUntil(_ due: UInt64, generation: UInt64) -> Bool {
        while true {
            if !isCurrent(generation) { return false }
            let now = DispatchTime.now().uptimeNanoseconds
            guard due > now else { return true }
            let remaining = Double(due - now) / 1_000_000_000
            // A whole slice at a time, and never a zero length sleep: a busy
            // loop here would burn a core for the length of a keyframe.
            let nap = min(remaining, slice)
            usleep(useconds_t(max(1, nap * 1_000_000)))
        }
    }

    /// Whether the generation a drain was started in is still current.
    private func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return self.generation == generation
    }

    /// Drops the rest of the frame on the wire. Called when the session goes
    /// away or a new stream replaces the old one, so a departed client is not
    /// sent a keyframe it cannot receive and an old resolution's frame does not
    /// delay the new stream's first keyframe.
    func cancel() {
        lock.lock()
        // Invalidate every drain already queued or sleeping. The next send()
        // captures the new generation and is unaffected.
        generation &+= 1
        // The wire is about to be idle; without this a new stream's first
        // frame would wait behind the abandoned frame's deadline.
        freeNanos = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    /// Blocks until the wire has nothing left to hand over. For the probe and
    /// for teardown; nothing on the encode queue may call it. This is not isBusy
    /// inverted: a frame may be on the wire and still be on time.
    @discardableResult
    func waitUntilIdle(_ timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isDraining {
            if Date() > deadline { return false }
            usleep(500)
        }
        return true
    }

    private var isDraining: Bool {
        lock.lock(); defer { lock.unlock() }
        return pendingFrames > 0
    }

    private func refillLocked() {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Double(now &- lastNanos) / 1_000_000_000
        lastNanos = now
        guard elapsed > 0 else { return }
        tokens = min(capacity, tokens + elapsed * rate)
    }
}
