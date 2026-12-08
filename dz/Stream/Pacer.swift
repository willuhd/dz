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
//  ceiling on bursts, not a clock.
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
//  over - microseconds - and while the wire is busy it skips the next picture
//  *before* encoding it. Dropping an encoded frame at this end would break the
//  reference chain at the far end, which costs exactly the keyframe all of this
//  exists to save, so nothing that has been encoded is ever dropped here.
//

import Foundation
import Darwin

final class Pacer {
    /// Bytes per second this stream puts on the wire: the profile, its parity
    /// and its headers. See wireRate(_:).
    private var rate: Double
    /// How much may be spent at once, before any waiting.
    private var capacity: Double
    private var tokens: Double
    private var lastNanos: UInt64

    private let lock = NSLock()
    /// Frames handed over and not finished. Anything above zero means the wire
    /// is still carrying a frame, which is what the encode queue checks.
    private var pendingFrames = 0
    private var cancelled = false
    /// Where the spreading happens. Serial, so datagrams reach the socket in
    /// the order they were encoded even though this is a second thread.
    private let wire = DispatchQueue(label: "dz.wire", qos: .userInteractive)
    /// Longest single sleep inside the pacing loop, so a cancellation is
    /// noticed within it rather than at the end of a paced frame.
    private let slice: TimeInterval = 0.005

    /// Called with (datagrams, bytes) as they actually leave, so the readout
    /// keeps counting what left rather than what was queued.
    var onSent: ((Int, Int) -> Void)?

    init(bytesPerSecond: Double, capacity: Double) {
        self.rate = max(1, bytesPerSecond)
        // The allowance is what the caller says it is. It used to be floored at
        // a whole second of the link - 750 KB on a 6 Mbps profile - which is
        // the stream's budget rather than a burst allowance, so nothing the
        // encoder produces could exceed it and the bucket never bit.
        self.capacity = max(1, capacity)
        self.tokens = self.capacity
        self.lastNanos = DispatchTime.now().uptimeNanoseconds
    }

    /// A pacer for a profile, or nil when the profile has no bitrate to pace.
    convenience init?(settings: StreamSettings) {
        guard let wireRate = Pacer.wireRate(settings) else { return nil }
        let frameBytes = wireRate / Double(max(1, settings.frameRate))
        // Six frames of slack and never less than 64 KB, so an ordinary frame
        // is free and only a real burst is shaped.
        self.init(bytesPerSecond: wireRate, capacity: max(64 * 1024, frameBytes * 6))
    }

    /// Bytes per second a profile actually puts on the wire.
    ///
    /// Not the encoder's bitrate: what travels is that plus the parity the
    /// frame is protected with and a header on every datagram. Pacing the
    /// encoder's number instead makes the pacer hand the link 13% less than the
    /// stream needs, so the bucket runs a deficit it can never recover and
    /// every frame ends up waiting - which is a permanent latency, and with the
    /// wire being a real thread now, a permanent frame drop. This number is the
    /// one the stream has to keep up with for a frame interval to hold a frame.
    static func wireRate(_ settings: StreamSettings) -> Double? {
        guard settings.bitrate > 0, settings.frameRate > 0 else { return nil }
        let datagrams = Double(settings.packetSize)
        let payload = datagrams - Double(VideoPacket.headerSize)
        guard payload > 0 else { return nil }
        return Double(settings.bitrate) / 8
            * (1 + max(0, settings.fecOverhead))
            * datagrams / payload
    }

    /// Applies a profile to this pacer.
    ///
    /// Retuned rather than replaced: a second pacer would pace a second frame
    /// onto the same socket at the same time and the two frames' datagrams
    /// would interleave. The frame already on the wire keeps the rate it
    /// started with; the next one uses the new one.
    func retune(settings: StreamSettings) {
        guard let wireRate = Pacer.wireRate(settings) else { return }
        let frameBytes = wireRate / Double(max(1, settings.frameRate))
        retune(bytesPerSecond: wireRate, capacity: max(64 * 1024, frameBytes * 6))
    }

    func retune(bytesPerSecond: Double, capacity: Double) {
        lock.lock()
        rate = max(1, bytesPerSecond)
        self.capacity = max(1, capacity)
        tokens = min(tokens, self.capacity)
        lock.unlock()
    }

    /// True while a frame is still being handed to the socket.
    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        return pendingFrames > 0
    }

    /// Hands one frame to the wire, and returns.
    ///
    /// The caller is the encode queue and it checks isBusy first, so there is
    /// never a second frame to hold; the count is kept rather than a flag so a
    /// caller that gets that wrong queues instead of reordering the stream.
    func send(_ fragments: [VideoPacket], through sender: VideoSender) {
        guard !fragments.isEmpty else { return }
        lock.lock()
        // A new frame means the wire is wanted again: cancelling drops what is
        // in flight, not the pacer. A host that accepted a client after one
        // left configures and sends again on the same session.
        cancelled = false
        pendingFrames += 1
        lock.unlock()
        wire.async { [weak self] in self?.drain(fragments, sender: sender) }
    }

    private func drain(_ fragments: [VideoPacket], sender: VideoSender) {
        defer {
            lock.lock(); pendingFrames -= 1; lock.unlock()
        }
        // What the frame costs on the wire, headers included: that is what the
        // link has to carry.
        var wireBytes = 0
        for fragment in fragments { wireBytes += VideoPacket.headerSize + fragment.payload.count }

        lock.lock()
        refillLocked()
        let covered = tokens >= Double(wireBytes)
        tokens = covered ? tokens - Double(wireBytes) : 0
        let bytesPerSecond = rate
        lock.unlock()

        // A frame the allowance cannot cover is the burst the allowance exists
        // to prevent, so it is spread from its own first datagram rather than
        // spending what is left of the allowance and waiting for the rest. The
        // wire time this frame takes is not credit the next ones can spend, so
        // the token level is left as it is and the clock is reset below.
        let spread = !covered
        var owed: TimeInterval = 0
        let start = DispatchTime.now().uptimeNanoseconds
        var sentPackets = 0
        var sentBytes = 0

        for fragment in fragments {
            let size = VideoPacket.headerSize + fragment.payload.count
            if spread {
                // The frame's k-th datagram is due k datagrams' worth of wire
                // time after the frame started: an absolute deadline, so one
                // late wakeup does not push everything after it as well.
                owed += Double(size) / bytesPerSecond
                let due = start &+ UInt64(max(0, owed) * 1_000_000_000)
                guard waitUntil(due) else { break }
            }
            guard !isCancelled else { break }
            sender.send(fragment)
            sentPackets += 1
            sentBytes += size
        }

        lock.lock()
        lastNanos = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
        if sentPackets > 0 { onSent?(sentPackets, sentBytes) }
    }

    /// Sleeps until the deadline, in slices, so a cancelled session is noticed
    /// inside one slice rather than at the end of a paced frame.
    private func waitUntil(_ due: UInt64) -> Bool {
        while true {
            if isCancelled { return false }
            let now = DispatchTime.now().uptimeNanoseconds
            guard due > now else { return true }
            let remaining = Double(due - now) / 1_000_000_000
            // A whole slice at a time, and never a zero length sleep: a busy
            // loop here would burn a core for the length of a keyframe.
            let nap = min(remaining, slice)
            usleep(useconds_t(max(1, nap * 1_000_000)))
        }
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Drops the rest of the frame on the wire. Called when the session goes
    /// away, so a departed client is not sent a keyframe it cannot receive.
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// Blocks until the wire is idle. For the probe and for teardown; nothing
    /// on the encode queue may call it.
    @discardableResult
    func waitUntilIdle(_ timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isBusy {
            if Date() > deadline { return false }
            usleep(500)
        }
        return true
    }

    private func refillLocked() {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Double(now &- lastNanos) / 1_000_000_000
        lastNanos = now
        guard elapsed > 0 else { return }
        tokens = min(capacity, tokens + elapsed * rate)
    }
}
