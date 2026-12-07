//
//  Pacer.swift
//  dz
//
//  Burst limiter for the video path.
//
//  Nothing here adapts to congestion; it stops one frame from being handed to
//  the link faster than the link is being paid for. Without it a frame's
//  fragments go out in a single loop and a keyframe is several hundred
//  datagrams in a few microseconds, so whatever bottleneck the path has sees a
//  burst and discards the tail of it, which is the frame the client needed and
//  will ask for again, costing another round trip and another burst.
//
//  The allowance is deliberately generous: several frames' worth. A steady
//  stream therefore never waits at all. This is a ceiling on bursts, not a
//  clock, and it must not become one, because the encode queue is the only
//  thread that can feed the encoder and a frame spent waiting here is a frame
//  not captured.
//

import Foundation
import Darwin

final class Pacer {
    /// Bytes per second the encoder is being paid for.
    private let rate: Double
    /// How much may be spent at once, before any waiting.
    private let capacity: Double
    private var tokens: Double
    private var lastNanos: UInt64

    init(bytesPerSecond: Double, capacity: Double) {
        self.rate = max(1, bytesPerSecond)
        self.capacity = max(bytesPerSecond, capacity)
        self.tokens = self.capacity
        self.lastNanos = DispatchTime.now().uptimeNanoseconds
    }

    /// A pacer for a profile, or nil when the profile has no bitrate to pace.
    convenience init?(settings: StreamSettings) {
        guard settings.bitrate > 0, settings.frameRate > 0 else { return nil }
        let bytesPerSecond = Double(settings.bitrate) / 8
        let frameBytes = bytesPerSecond / Double(settings.frameRate)
        // Six frames of slack and never less than 64 KB, so an ordinary frame
        // is free and only a real burst is shaped.
        self.init(bytesPerSecond: bytesPerSecond, capacity: max(64 * 1024, frameBytes * 6))
    }

    private func refill() {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Double(now &- lastNanos) / 1_000_000_000
        lastNanos = now
        guard elapsed > 0 else { return }
        tokens = min(capacity, tokens + elapsed * rate)
    }

    /// Accounts for a frame's bytes, waiting only if the allowance is spent.
    ///
    /// The deficit is charged whether or not the wait covered it: carrying it
    /// over would make the next frame pay again for a burst already sent, and
    /// the queue would fall further behind with every frame. maxWait bounds the
    /// stall, so a frame that cannot be paced costs a bounded delay rather than
    /// a dropped capture.
    @discardableResult
    func spend(_ bytes: Int, maxWait: TimeInterval = 0.12) -> TimeInterval {
        guard bytes > 0, maxWait > 0 else { return 0 }
        refill()
        let want = Double(bytes)
        if tokens >= want {
            tokens -= want
            return 0
        }
        let needed = (want - tokens) / rate
        let wait = min(needed, maxWait)
        tokens = 0
        guard wait > 0.0005 else { return 0 }
        usleep(useconds_t(wait * 1_000_000))
        lastNanos = DispatchTime.now().uptimeNanoseconds
        return wait
    }
}
