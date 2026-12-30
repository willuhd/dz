//
//  Congestion.swift
//  dz
//
//  Turns what the client measured into the redundancy a frame needs, and the
//  bitrate the link can carry.
//
//  The previous controller had two states. Parity was either the profile's
//  ratio or double it, and the choice flipped on whether a single frame had
//  been lost in the previous second. Because parity is a whole number of
//  blocks, doubling 10% changes nothing at all on a frame of twelve fragments
//  - 1.2 blocks rounds up to 2 either way - and twelve fragments is where a
//  1080p delta frame lives. So the loop could not express an intermediate
//  answer even when one existed, and it could never go below the profile's
//  number because that number was also its floor.
//
//  This one is built the other way round. The client reports the fragments the
//  link actually lost, which is the cause, and the frames it had to give up
//  on, which is the damage. The desired overhead is the smoothed loss rate,
//  and the safety multiple on top of it is what searches: it climbs while
//  frames are still being lost and relaxes while they are not, which settles
//  on the smallest protection that holds the residual frame loss under target.
//  The same two numbers move the bitrate, because parity is the smaller half
//  of the answer - paying for redundancy you did not need is cheaper than
//  losing frames, and cheaper still is asking for fewer bits. The profile's
//  number is what the wire may carry, and parity is paid out of it: the
//  encoder's rate is that budget divided by the parity the fragments are built
//  with, whether or not the user turned adaptation on. Adaptation only ever
//  scales the budget down.
//

import Foundation

final class Congestion {
    /// The ratio the profile asked for. Seed for the estimate, and the answer
    /// while there is no measurement to go on.
    private(set) var profileOverhead: Double
    /// The smallest overhead the wire can actually carry while FEC is on:
    /// one parity block per frame, expressed as a fraction of the average
    /// frame's data fragments. The controller may want less on a clean link,
    /// but `FEC.parityCount` never sends less than one block, so pricing and
    /// budgeting below this floor understates the real wire cost.
    private var minimumOverhead: Double = 0
    /// Fraction of decoded frames the client replaced before presenting them,
    /// smoothed. This is the client's own bottleneck, not the link's.
    private var coalescedFraction: Double = 0
    /// Fraction of fragments the link lost, smoothed. The seed is the
    /// profile's ratio: with no measurement yet that is the best guess there
    /// is, and from the first report the link decides.
    private(set) var fragmentLoss: Double
    /// Fraction of frames given up on, smoothed the same way.
    private(set) var frameLoss: Double = 0
    /// Redundancy per unit of measured loss. One means "send exactly the loss
    /// that was measured"; more means the loss is burstier than its average,
    /// which is what the frame counter is for.
    private(set) var safety: Double = 1
    /// Scale on the configured frame rate, 0.35...1. Loss is paid for by
    /// reducing cadence and keeping each delivered picture's bits first, not
    /// by leaving the frame rate high and crushing every picture with a lower
    /// bitrate. At 75 fps dropping to ~64 is visually much cheaper than cutting
    /// 8 Mbps to 6.8 Mbps at the same 75 pictures.
    private(set) var frameRateScale: Double = 1
    /// Scale on the configured bitrate, 0.25...1. Reached only after cadence
    /// has already fallen to its floor.
    private(set) var bitrateScale: Double = 1
    /// False until a report carried the counters this needs. Until then the
    /// profile's ratio is what goes out.
    private(set) var hasMeasurement = false

    /// A frame in a thousand. Deliberately far below a fragment target: one
    /// lost frame is a broken reference chain, not a few missing bytes.
    static let targetFrameLoss = 0.001
    static let minimumFrameRateScale = 0.35
    private static let safetyFloor = 1.0
    private static let safetyCeiling = 8.0
    private static let minimumBitrateScale = 0.25
    /// How much of each new window replaces the estimate.
    private static let alpha = 0.3

    private var cleanWindows = 0
    private var raiseWindows = 0

    init(profileOverhead: Double) {
        let seed = max(0, min(1, profileOverhead))
        self.profileOverhead = seed
        self.fragmentLoss = seed
    }

    /// Back to the profile, for a session that was just configured.
    func reset(profileOverhead: Double) {
        let seed = max(0, min(1, profileOverhead))
        self.profileOverhead = seed
        fragmentLoss = seed
        frameLoss = 0
        coalescedFraction = 0
        safety = 1
        frameRateScale = 1
        bitrateScale = 1
        hasMeasurement = false
        cleanWindows = 0
        raiseWindows = 0
    }

    /// Sets the parity floor the wire actually pays while FEC is on.
    func setMinimumOverhead(_ floor: Double) {
        minimumOverhead = max(0, min(1, floor))
    }

    /// One second of the link, as the client saw it.
    func absorb(_ report: LinkReport) {
        guard let erased = report.erased, let released = report.released else {
            // A client from before these counters existed. Keep the profile's
            // ratio rather than sizing parity from a number nobody measured.
            hasMeasurement = false
            return
        }
        // A window with no data fragments, no dropped frames and nothing
        // released is a dead link or a completely idle one, not a clean link.
        // Treating it as clean relaxed parity and rate while nothing arrived.
        let received = Double(report.dataReceived ?? report.received)
        let dropped = Double(report.dropped)
        let shown = Double(released)
        // Frames gated because their reference chain was already broken are
        // client-side recovery, not link loss. Charging them to the link made
        // one lost frame look like a 100% frame-loss window and crushed the
        // rate for the next several seconds.
        let gated = Double(report.gated ?? 0)
        let linkDropped = max(0, dropped - gated)
        // `received` counts every parsed datagram, including parity. Dividing
        // lost data by that under-reads loss as redundancy rises. New peers
        // send the unique data-fragment count; old peers keep the old field.
        let lost = Double(erased)
        let hasFragmentData = received + lost > 0
        let hasFrameVerdict = shown > 0 || linkDropped > 0
        guard hasFragmentData || hasFrameVerdict else { return }
        hasMeasurement = true

        if hasFragmentData {
            let observedFragmentLoss = lost / (received + lost)
            // About a two window half life: long enough that one burst does not
            // define the link, short enough to follow a link that changes.
            fragmentLoss = fragmentLoss * (1 - Self.alpha) + observedFragmentLoss * Self.alpha
        }
        // A window with no released frame and no link-dropped frame carries no
        // frame-loss verdict: it is still assembling, or every frame was gated
        // by a broken reference chain. Keep the fragment measurement, but do
        // not treat the missing frame outcome as a clean window.
        guard hasFrameVerdict else { return }

        let observedFrameLoss = linkDropped / (linkDropped + shown)
        frameLoss = frameLoss * (1 - Self.alpha) + observedFrameLoss * Self.alpha

        // The search. The comparison is against a rate, not against a single
        // event: one frame lost out of a thousand in a window is exactly the
        // target, and must not push the multiple up. A window at or below the
        // target is clean enough to relax, even if it carried a rare drop.
        if linkDropped > 0, observedFrameLoss > Self.targetFrameLoss {
            safety = min(Self.safetyCeiling, safety * 1.25)
            cleanWindows = 0
        } else if observedFrameLoss <= Self.targetFrameLoss {
            cleanWindows += 1
            if cleanWindows >= 3 {
                safety = max(Self.safetyFloor, safety * 0.85)
                cleanWindows = 0
            }
        } else {
            cleanWindows = 0
        }

        // The same signal on delivery. Cadence pays first. Cutting bitrate at
        // a fixed high frame rate starves every picture; fewer pictures at the
        // same per-picture budget stays legible. Bitrate is reduced only once
        // cadence is already at its floor. Both are applied only when the
        // caller enabled adaptive mode; pinned sessions still run at their
        // configured rate and budget.
        var presentationPressure = false
        if let coalesced = report.coalesced, let presented = report.presented {
            let total = Double(coalesced) + Double(presented)
            let observed = total > 0 ? Double(coalesced) / total : 0
            coalescedFraction = coalescedFraction * (1 - Self.alpha) + observed * Self.alpha
            if coalescedFraction > 0.05 {
                presentationPressure = true
                if frameRateScale > Self.minimumFrameRateScale {
                    frameRateScale = max(Self.minimumFrameRateScale, frameRateScale * 0.9)
                } else {
                    bitrateScale = max(Self.minimumBitrateScale, bitrateScale * 0.9)
                }
                raiseWindows = 0
            }
        }
        if observedFrameLoss > Self.targetFrameLoss * 5 {
            if frameRateScale > Self.minimumFrameRateScale {
                frameRateScale = max(Self.minimumFrameRateScale, frameRateScale * 0.85)
            } else {
                bitrateScale = max(Self.minimumBitrateScale, bitrateScale * 0.85)
            }
            raiseWindows = 0
        } else if observedFrameLoss > Self.targetFrameLoss {
            if frameRateScale > Self.minimumFrameRateScale {
                frameRateScale = max(Self.minimumFrameRateScale, frameRateScale * 0.95)
            } else {
                bitrateScale = max(Self.minimumBitrateScale, bitrateScale * 0.95)
            }
            raiseWindows = 0
        } else {
            if presentationPressure {
                raiseWindows = 0
            } else {
                raiseWindows += 1
                if raiseWindows >= 5 {
                    if frameRateScale < 1 {
                        frameRateScale = min(1, frameRateScale * 1.08)
                    } else {
                        bitrateScale = min(1, bitrateScale * 1.05)
                    }
                    raiseWindows = 0
                }
            }
        }
    }

    /// The parity fraction to fragment this frame with.
    ///
    /// A keyframe carries a little more: it is the frame a client waits for
    /// after a gap, and losing it costs another round of asking.
    func overhead(keyframe: Bool) -> Double {
        // Zero in the profile means off, and stays off: it is the one value
        // that means "send no parity", and a controller that overrode it would
        // be lying about a switch.
        guard profileOverhead > 0 else { return 0 }
        if !hasMeasurement {
            return min(1, max(minimumOverhead, profileOverhead))
        }
        // Half the frame is the ceiling. Beyond that the redundancy is the
        // stream, and a link that needs it needs a lower bitrate, not more
        // parity: simulation of this loop against a capacity limit spends more
        // time recovering from 100% parity than from the loss it was for.
        let base = min(0.5, fragmentLoss * safety)
        let want = keyframe ? base * 1.5 : base
        return min(1, max(minimumOverhead, want))
    }

    /// The cadence the host should actually deliver. Pinned sessions always
    /// keep the configured frame rate. Adaptive sessions start there and shed
    /// pictures only when measured frame loss exceeds target; the encoder's
    /// configured rate stays the same, so each remaining picture keeps its bits.
    func targetFrameRate(configured: Int, adaptive: Bool) -> Int {
        guard configured > 0 else { return configured }
        guard adaptive else { return configured }
        return max(1, Int((Double(configured) * frameRateScale).rounded()))
    }

    /// The bitrate to configure the encoder with: the profile's number, less
    /// what parity costs.
    ///
    /// The profile's bitrate is the WIRE budget - what the link may carry - and
    /// not what the encoder may emit. Parity rides on the same wire, so it is
    /// paid out of that budget, always: the encoder gets `budget / (1 + parity)`.
    /// Dividing only when `adaptive` was on - and it is off by default - let a
    /// session pinned at 6 Mbps run the encoder at the full picture rate while
    /// parity climbed to its 0.5 ceiling and nothing spent the allowance it was
    /// given: 9.32 Mbps offered to a 4 Mbps link, 34 "reconnecting video" in
    /// 60 s, 0.40 fps delivered (dx session harness, 720p60/6 Mbps fec10). The
    /// old frame-dropping in the pacer was what had been limiting the rate.
    ///
    /// `adaptive` is the scale and the whole of it: off, the budget is the
    /// profile's number exactly, so the wire never runs above what the user
    /// typed; on, the controller may pull the budget down to a quarter of it,
    /// and may never push it above.
    func bitrate(configured: Int, adaptive: Bool) -> Int {
        guard configured > 0 else { return configured }
        let budget = Double(configured) * (adaptive ? bitrateScale : 1)
        // The parity those same bytes will be built with: the profile's ratio
        // until there is a measurement, the link's own loss after, and never
        // above the 0.5 ceiling - which still leaves the encoder two thirds of
        // the budget rather than the whole of it and the redundancy besides.
        let forData = budget / (1 + overhead(keyframe: false))
        // Round to 10 kbps for a stable encoder target, but the profile is a
        // ceiling: encoder plus parity may never exceed the wire budget. The
        // old 100 kbps floor could push a 100 kbps profile to 100 kbps of
        // video plus parity - 150 kbps on the wire - when the profile itself
        // was the whole budget. The floor is capped at the data share, and
        // the result is clamped to it so rounding up cannot cross the budget.
        let dataBudget = Int(forData)
        let rounded = Int((forData / 10_000).rounded()) * 10_000
        let floor = min(100_000, dataBudget)
        return max(0, min(max(floor, rounded), dataBudget))
    }

    /// Whether the difference is worth rebuilding the encoder for.
    static func worthRetuning(from current: Int, to wanted: Int) -> Bool {
        guard current > 0 else { return false }
        return abs(Double(wanted) - Double(current)) / Double(current) > 0.15
    }
}
