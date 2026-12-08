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
//  losing frames, and cheaper still is asking for fewer bits. That half of the
//  loop only runs when the user turned adaptation on: a pinned session runs at
//  exactly the number the user set, and this keeps to parity, which is the part
//  that estimates either way.
//

import Foundation

final class Congestion {
    /// The ratio the profile asked for. Seed for the estimate, and the answer
    /// while there is no measurement to go on.
    private(set) var profileOverhead: Double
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
    /// Scale on the configured bitrate, 0.25...1.
    private(set) var bitrateScale: Double = 1
    /// False until a report carried the counters this needs. Until then the
    /// profile's ratio is what goes out.
    private(set) var hasMeasurement = false

    /// A frame in a thousand. Deliberately far below a fragment target: one
    /// lost frame is a broken reference chain, not a few missing bytes.
    static let targetFrameLoss = 0.001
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
        safety = 1
        bitrateScale = 1
        hasMeasurement = false
        cleanWindows = 0
        raiseWindows = 0
    }

    /// One second of the link, as the client saw it.
    func absorb(_ report: LinkReport) {
        guard let erased = report.erased, let released = report.released else {
            // A client from before these counters existed. Keep the profile's
            // ratio rather than sizing parity from a number nobody measured.
            hasMeasurement = false
            return
        }
        hasMeasurement = true

        let received = Double(report.received)
        let lost = Double(erased)
        let observedFragmentLoss = (received + lost) > 0 ? lost / (received + lost) : 0
        // About a two window half life: long enough that one burst does not
        // define the link, short enough to follow a link that changes.
        fragmentLoss = fragmentLoss * (1 - Self.alpha) + observedFragmentLoss * Self.alpha

        let dropped = Double(report.dropped)
        let shown = Double(released)
        let observedFrameLoss = (dropped + shown) > 0 ? dropped / (dropped + shown) : 0
        frameLoss = frameLoss * (1 - Self.alpha) + observedFrameLoss * Self.alpha

        // The search. The comparison is against a rate, not against a single
        // event: one frame lost out of a thousand in a window is exactly the
        // target, and must not push the multiple up.
        if dropped > 0, observedFrameLoss > Self.targetFrameLoss {
            safety = min(Self.safetyCeiling, safety * 1.25)
            cleanWindows = 0
        } else if dropped == 0 {
            cleanWindows += 1
            if cleanWindows >= 3 {
                safety = max(Self.safetyFloor, safety * 0.85)
                cleanWindows = 0
            }
        } else {
            cleanWindows = 0
        }

        // The same signal on the rate. Slower than the parity loop on purpose:
        // a rebuilt encoder costs a keyframe, and parity is the cheaper answer
        // to the same problem.
        if observedFrameLoss > Self.targetFrameLoss * 5 {
            bitrateScale = max(Self.minimumBitrateScale, bitrateScale * 0.85)
            raiseWindows = 0
        } else if observedFrameLoss > Self.targetFrameLoss {
            bitrateScale = max(Self.minimumBitrateScale, bitrateScale * 0.95)
            raiseWindows = 0
        } else if dropped == 0 {
            raiseWindows += 1
            // Five clean windows, five percent. Ten windows took so long to
            // walk back up that a link which lost capacity for one second
            // stayed under-used for a minute; climbing faster than this
            // oscillates, because every overshoot costs a burst of lost
            // frames. Against a modelled queue, this is the rate that reaches
            // the capacity and holds it.
            if raiseWindows >= 5 {
                bitrateScale = min(1, bitrateScale * 1.05)
                raiseWindows = 0
            }
        } else {
            raiseWindows = 0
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
        guard hasMeasurement else { return profileOverhead }
        // Half the frame is the ceiling. Beyond that the redundancy is the
        // stream, and a link that needs it needs a lower bitrate, not more
        // parity: simulation of this loop against a capacity limit spends more
        // time recovering from 100% parity than from the loss it was for.
        let want = min(0.5, fragmentLoss * safety)
        return min(1, max(0, keyframe ? want * 1.5 : want))
    }

    /// The bitrate to configure the encoder with, given what the profile asked
    /// for and what the link has been doing.
    ///
    /// `adaptive` is the user's answer and the whole of it. Off, the profile's
    /// number is the rate, exactly: the controller may not scale the encoder,
    /// and the parity it sizes from the same measurements is the only thing it
    /// spends them on. On, the result is at most the profile's number.
    func bitrate(configured: Int, adaptive: Bool) -> Int {
        guard adaptive, hasMeasurement, configured > 0 else { return configured }
        // Parity is not free and it is not extra: it comes out of the same
        // allowance. Leaving it out let a lossy link raise its own load, which
        // is the opposite of what the loss asked for - at full parity the
        // stream offered twice the bits it had been told it could have.
        let budget = Double(configured) * bitrateScale
        let forData = budget / (1 + overhead(keyframe: false))
        return max(100_000, Int((forData / 10_000).rounded()) * 10_000)
    }

    /// Whether the difference is worth rebuilding the encoder for.
    static func worthRetuning(from current: Int, to wanted: Int) -> Bool {
        guard current > 0 else { return false }
        return abs(Double(wanted) - Double(current)) / Double(current) > 0.10
    }
}
