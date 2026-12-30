//
//  VideoPacket.swift
//  dz
//
//  The video wire format.
//
//  An encoded frame is cut into datagrams carrying a frame index, a fragment
//  index, the number of data fragments, and the total frame size. The last one
//  exists so parity blocks can be trimmed back to exact length on recovery.
//
//  Parity packets carry the same frame index with a fragment index at or past
//  the data count, so a receiver can tell which is which without any extra
//  negotiation.
//
//  Input does not travel here. dz owns the pointer and the keyboard itself.
//

import Foundation

/// One datagram. Fixed 24-byte header, then payload.
struct VideoPacket: Equatable {
    static let magic: UInt16 = 0x647A  // "dz"
    static let version: UInt8 = 1
    static let headerSize = 24

    /// Sized for a 1280-byte tunnel MTU, which is what Tailscale hands out, so
    /// nothing depends on IP fragmentation.
    static let defaultMTU = 1200

    struct Flags: OptionSet {
        let rawValue: UInt8
        static let keyframe = Flags(rawValue: 1 << 0)
        static let parity = Flags(rawValue: 1 << 1)
    }

    var frameIndex: UInt32
    var fragmentIndex: UInt16
    /// Number of data fragments; parity fragments sit above this.
    var fragmentCount: UInt16
    var flags: Flags
    var timestampMicros: UInt64
    /// Bytes in the whole encoded frame, before fragmentation.
    var totalBytes: UInt32
    var payload: Data

    var isKeyframe: Bool { flags.contains(.keyframe) }
    var isParity: Bool { flags.contains(.parity) }

    func encoded() -> Data {
        var out = Data(capacity: Self.headerSize + payload.count)
        out.append(UInt8(truncatingIfNeeded: Self.magic >> 8))
        out.append(UInt8(truncatingIfNeeded: Self.magic))
        out.append(Self.version)
        out.append(flags.rawValue)
        for shift in [24, 16, 8, 0] { out.append(UInt8(truncatingIfNeeded: frameIndex >> UInt32(shift))) }
        out.append(UInt8(truncatingIfNeeded: fragmentIndex >> 8))
        out.append(UInt8(truncatingIfNeeded: fragmentIndex))
        out.append(UInt8(truncatingIfNeeded: fragmentCount >> 8))
        out.append(UInt8(truncatingIfNeeded: fragmentCount))
        for shift in [56, 48, 40, 32, 24, 16, 8, 0] {
            out.append(UInt8(truncatingIfNeeded: timestampMicros >> UInt64(shift)))
        }
        for shift in [24, 16, 8, 0] { out.append(UInt8(truncatingIfNeeded: totalBytes >> UInt32(shift))) }
        out.append(payload)
        return out
    }

    static func decode(_ datagram: Data) -> VideoPacket? {
        guard datagram.count >= headerSize else { return nil }
        let b = [UInt8](datagram)
        guard UInt16(b[0]) << 8 | UInt16(b[1]) == magic, b[2] == version else { return nil }
        let flags = Flags(rawValue: b[3])
        let frameIndex = UInt32(b[4]) << 24 | UInt32(b[5]) << 16 | UInt32(b[6]) << 8 | UInt32(b[7])
        let fragmentIndex = UInt16(b[8]) << 8 | UInt16(b[9])
        let fragmentCount = UInt16(b[10]) << 8 | UInt16(b[11])
        var timestamp: UInt64 = 0
        for i in 12..<20 { timestamp = timestamp << 8 | UInt64(b[i]) }
        let totalBytes = UInt32(b[20]) << 24 | UInt32(b[21]) << 16 | UInt32(b[22]) << 8 | UInt32(b[23])
        guard fragmentCount > 0 else { return nil }
        // Data fragments must sit inside the data count; parity sits above it.
        if !flags.contains(.parity), fragmentIndex >= fragmentCount { return nil }
        let payload = Data(b[headerSize...])
        return VideoPacket(frameIndex: frameIndex, fragmentIndex: fragmentIndex,
                           fragmentCount: fragmentCount, flags: flags,
                           timestampMicros: timestamp, totalBytes: totalBytes, payload: payload)
    }
}

/// Cuts a frame into datagrams, with optional parity.
enum VideoFragmenter {
    /// Fragment sizes are padded to a constant so every data block is directly
    /// usable as a Reed-Solomon block, and the frame length in the header tells
    /// the receiver where the real data stops.
    ///
    /// Only the last fragment is ever padded, and that padding is not sent: the
    /// header already carries the exact frame length, so transmitting the zeros
    /// spent the tail of every frame on nothing. It was 5.8% of a typical
    /// 1080p delta. Parity blocks stay full length because Reed-Solomon needs
    /// equal blocks, and the receiver pads again before recovery.
    static func fragments(for frame: Data, frameIndex: UInt32, timestampMicros: UInt64,
                          keyframe: Bool, mtu: Int = VideoPacket.defaultMTU,
                          parityOverhead: Double = 0) -> [VideoPacket] {
        let room = max(1, mtu - VideoPacket.headerSize)
        let count = max(1, (frame.count + room - 1) / room)
        guard count <= Int(UInt16.max) else { return [] }

        var flags: VideoPacket.Flags = []
        if keyframe { flags.insert(.keyframe) }

        var data: [Data] = []
        data.reserveCapacity(count)
        for index in 0..<count {
            let start = frame.startIndex + index * room
            let end = min(start + room, frame.endIndex)
            var block = frame.subdata(in: start..<end)
            if block.count < room { block.append(Data(repeating: 0, count: room - block.count)) }
            data.append(block)
        }

        // The real length of the final fragment. Every other one is a full
        // block; this is what is left over, and it is all that is sent of it.
        let tailBytes = max(1, frame.count - (count - 1) * room)
        var out: [VideoPacket] = []
        out.reserveCapacity(count)
        for index in 0..<count {
            let payload = index == count - 1 ? Data(data[index].prefix(tailBytes)) : data[index]
            out.append(VideoPacket(frameIndex: frameIndex, fragmentIndex: UInt16(index),
                                   fragmentCount: UInt16(count), flags: flags,
                                   timestampMicros: timestampMicros,
                                   totalBytes: UInt32(frame.count), payload: payload))
        }

        // GF(256) columns repeat every 255 data fragments, so a single block
        // with more than 255 data fragments is singular. Split the frame into
        // independent blocks of at most FEC.videoBlockSize data fragments,
        // each with its own parity. 128 rather than 255 leaves room for the
        // requested parity ratio: a 255-data block can carry only one parity
        // shard, which left large keyframes almost unprotected. Parity
        // fragment indices are strided by FEC.videoBlockSize per block:
        // count + blockIndex * FEC.videoBlockSize + j.
        let blockSize = FEC.videoBlockSize
        let blockCount = (count + blockSize - 1) / blockSize
        for blockIndex in 0..<blockCount {
            let start = blockIndex * blockSize
            let end = min(count, start + blockSize)
            let parity = FEC.parityCount(for: end - start, overhead: parityOverhead)
            guard parity > 0 else { continue }
            let baseIndex = count + blockIndex * blockSize
            // A frame close to UInt16.max cannot index parity past the wire's
            // 16-bit fragment field; send what fits rather than trapping in
            // the conversion.
            guard baseIndex <= Int(UInt16.max) else { break }
            let blocks = FEC.encode(data: Array(data[start..<end]), parity: parity)
            for (offset, block) in blocks.enumerated() {
                guard let fragmentIndex = UInt16(exactly: baseIndex + offset) else { break }
                out.append(VideoPacket(frameIndex: frameIndex,
                                       fragmentIndex: fragmentIndex,
                                       fragmentCount: UInt16(count),
                                       flags: flags.union(.parity),
                                       timestampMicros: timestampMicros,
                                       totalBytes: UInt32(frame.count), payload: block))
            }
        }
        return out
    }
}

/// Rebuilds frames from datagrams that arrive out of order, twice, or not at
/// all. A frame that cannot be completed is dropped rather than shown torn.
final class FrameAssembler {
    private let maxAgeNanos: UInt64
    /// A missing frame blocks every later one, so waiting the full keyframe
    /// reassembly window to give up on it stalls the whole picture. Gap/ready
    /// expiry and incomplete delta frames use a link-derived bound; a keyframe's
    /// own fragments still get the full window because they arrive paced.
    /// These are updated from the measured round trip and jitter, so a fast
    /// local link does not hold every frame behind a 750 ms reorder window and
    /// a high-jitter path gets the time it actually needs.
    private var gapTimeoutNanos: UInt64
    private var deltaTimeoutNanos: UInt64
    private let maxBufferedBytes: Int
    private struct Entry {
        var data: [UInt16: VideoPacket]
        var parity: [Int: Data]
        var count: UInt16
        var totalBytes: UInt32
        var first: UInt64
        var last: UInt64
        var keyframe: Bool
        var byteCount: Int {
            data.values.reduce(0) { $0 + $1.payload.count } + parity.values.reduce(0) { $0 + $1.count }
        }
    }
    /// Payload bytes retained across pending, parity and ready frames. This is
    /// the bound the per-frame counts could not give: 24 frames times 4,096
    /// fragments of nearly 2 KB could otherwise pin hundreds of megabytes.
    private var bufferedBytes = 0
    private var pending: [UInt32: Entry] = [:]
    /// Completed frame indexes, so a late fragment is recognised in
    /// constant time instead of scanning a list for every datagram.
    private var recentlyCompleted = Set<UInt32>()
    private var completionOrder: [UInt32] = []

    /// Frames are released strictly in order.
    ///
    /// A completed frame is held until every frame before it has been released
    /// or given up on. Without this, a jittery link delivers frame N+1 before N,
    /// the decoder is handed them out of order, every frame after a gap fails to
    /// decode, and the stream never recovers because each failure asks for
    /// another keyframe.
    private var nextExpected: UInt32 = 0
    private var ready: [UInt32: Data] = [:]
    private var readySince: [UInt32: UInt64] = [:]
    private var readyKeyframe: [UInt32: Bool] = [:]
    /// When the first fragment of each completed frame arrived, so the release
    /// path can report how long the frame waited for reassembly and reordering.
    private var readyFirst: [UInt32: UInt64] = [:]
    /// When the frame currently being waited for was first noticed missing.
    private var gapSince: UInt64?
    /// True until a self-contained frame has been released.
    ///
    /// A delta frame is only valid after the frame it references. Releasing one
    /// after a gap decodes into blocks and gradients rather than into an error,
    /// so the picture stays wrong until something throws the decoder away.
    /// Every packet carries the keyframe flag, so the stream can start where it
    /// actually starts.
    private var needsKeyframe = true

    /// True while the stream cannot be decoded as it stands.
    var waitingForKeyframe: Bool { needsKeyframe }
    /// How many times a frame was given up on. The client watches this so it
    /// knows the reference chain is broken without the assembler holding
    /// frames back, which made a lost frame look like a dead stream.
    private(set) var gaps = 0
    /// Whether the frame returned by the last call can start a decode.
    private(set) var lastReleasedKeyframe = false
    /// How long the frame returned by the last call waited from its first
    /// fragment's arrival until release. Includes reassembly and any reorder
    /// hold behind a gap; zero before the first frame is released.
    private(set) var lastReleasedWaitMicros: UInt64 = 0

    /// Fragments the link lost, counted once each: the ones parity had to
    /// rebuild and the ones it could not. Deltas of this are the loss rate the
    /// sender sizes its parity from.
    private(set) var erased = 0
    /// Frames released whole. Against `dropped`, this is the residual frame
    /// loss the sender's controller aims at.
    private(set) var released = 0
    private(set) var received = 0
    /// Unique data fragments stored. Excludes parity, duplicates, stale and
    /// malformed datagrams, so the loss controller divides lost data by data
    /// actually offered rather than by datagrams inflated with redundancy.
    private(set) var dataReceived = 0
    private(set) var duplicates = 0
    private(set) var dropped = 0
    /// Frames intentionally dropped because their reference chain was already
    /// broken (or superseded by a keyframe). They are client-side gating, not
    /// link loss, so the congestion controller must not charge them to the link.
    private(set) var gated = 0
    private(set) var stale = 0
    private(set) var recovered = 0
    private(set) var malformed = 0

    init(maxAgeSeconds: Double = 1.0, maxBufferedBytes: Int = 32 * 1024 * 1024) {
        // maxAgeSeconds can be derived from a peer's reported settings; clamp
        // it to a finite range before the nanosecond conversion so a hostile
        // or broken value cannot trap here.
        let seconds = maxAgeSeconds.isFinite ? min(max(maxAgeSeconds, 0), 60) : 1.0
        maxAgeNanos = UInt64(seconds * 1_000_000_000)
        // Until the client has a link measurement, use the full age window.
        // The receive loop replaces both bounds from measured RTT and jitter
        // as soon as it has a sample; tests and short-lived assemblers keep
        // the old maxAge-derived bound.
        gapTimeoutNanos = maxAgeNanos
        deltaTimeoutNanos = maxAgeNanos
        self.maxBufferedBytes = max(1, maxBufferedBytes)
    }

    /// Sets the reorder/gap and incomplete-delta windows from the client's
    /// current link estimate. Called on the receive queue, which owns the
    /// assembler, so the update is not raced by ingest or expiry.
    func updateTimeouts(gapSeconds: Double, deltaSeconds: Double) {
        let ceiling = Double(maxAgeNanos) / 1_000_000_000
        let gap = gapSeconds.isFinite ? min(max(gapSeconds, 0), ceiling) : ceiling
        let delta = deltaSeconds.isFinite ? min(max(deltaSeconds, 0), ceiling) : ceiling
        gapTimeoutNanos = UInt64(gap * 1_000_000_000)
        deltaTimeoutNanos = UInt64(delta * 1_000_000_000)
    }

    /// Frames that can be waiting at once, and fragments per frame. Both come
    /// from the network, so both are bounded.
    private let maxPendingFrames = 128
    private let maxFragments = Int(UInt16.max)
    /// Completed frames waiting behind a gap. A lossy second at 75 fps is 75
    /// frames at most; 128 leaves reorder headroom while stopping an attacker
    /// from accumulating completed frames for ever (they used to be unbounded).
    private let maxReadyFrames = 128
    /// Whether `nextExpected` has been anchored to a real frame yet. Before
    /// that, a host may start at any frame index (including near UInt32.max)
    /// and the wrap-aware comparisons have no meaningful origin.
    private var hasEstablishedSequence = false

    /// Whether a frame is behind another in the modular frame-index space.
    private static func isBefore(_ a: UInt32, _ b: UInt32) -> Bool {
        let distance = b &- a
        return distance > 0 && distance < 0x8000_0000
    }

    private static func isAfter(_ a: UInt32, _ b: UInt32) -> Bool {
        isBefore(b, a)
    }

    func ingest(_ packet: VideoPacket, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Data? {
        received += 1
        guard packet.fragmentCount > 0, Int(packet.fragmentCount) <= maxFragments else {
            malformed += 1
            return nil
        }
        guard pending.count < maxPendingFrames || pending[packet.frameIndex] != nil else {
            malformed += 1
            return nil
        }
        if recentlyCompleted.contains(packet.frameIndex) { stale += 1; return nil }
        if hasEstablishedSequence, Self.isBefore(packet.frameIndex, nextExpected) {
            stale += 1
            return nil
        }
        // Joining a stream that is already running. The threshold matters: a
        // frame that is merely a little ahead is ordinary reordering and must
        // wait, only a jump this far means the sequence started long ago.
        //
        // While a keyframe is owed, only a keyframe may set the starting point.
        // Moving to a delta here is what used to leave a complete keyframe
        // already behind us, waiting for a keyframe that could never arrive.
        if pending.isEmpty, ready.isEmpty {
            // Wrapping forward distance. Checked "+ 30" trapped when a
            // keyframe near UInt32.max advanced nextExpected. A distance past
            // half the space is a frame behind us, not a resynchronisation.
            let ahead = packet.frameIndex &- nextExpected
            if ahead > 30, ahead < 0x8000_0000, !needsKeyframe {
                nextExpected = packet.frameIndex
                needsKeyframe = true
                gapSince = nil
            }
        }
        if needsKeyframe, packet.isKeyframe,
           !hasEstablishedSequence || Self.isAfter(packet.frameIndex, nextExpected) {
            skip(to: packet.frameIndex)
        }

        var entry: Entry
        if let existing = pending[packet.frameIndex] {
            // Every fragment of a frame must describe the same frame. Taking
            // the metadata from whichever datagram arrived first let a later
            // one change counts or lie about the frame's length and flags.
            guard existing.count == packet.fragmentCount,
                  existing.totalBytes == packet.totalBytes,
                  existing.keyframe == packet.isKeyframe else {
                malformed += 1
                return nil
            }
            entry = existing
            entry.last = now
        } else {
            entry = Entry(data: [:], parity: [:], count: packet.fragmentCount,
                          totalBytes: packet.totalBytes, first: now, last: now,
                          keyframe: packet.isKeyframe)
        }

        if packet.isParity {
            // A parity index below the data count is not a parity index at all.
            // Parity is grouped into independent blocks of FEC.videoBlockSize
            // data fragments: offset blockIndex * FEC.videoBlockSize + j is
            // shard j of block blockIndex. Offsets past the last block the
            // declared data count can have are malformed rather than a reason
            // to keep an unbounded dictionary.
            guard packet.fragmentIndex >= entry.count else { malformed += 1; return nil }
            let offset = Int(packet.fragmentIndex) - Int(entry.count)
            let blockCount = (Int(entry.count) + FEC.videoBlockSize - 1) / FEC.videoBlockSize
            guard offset < blockCount * FEC.videoBlockSize else { malformed += 1; return nil }
            let added = packet.payload.count - (entry.parity[offset]?.count ?? 0)
            guard added <= 0 || bufferedBytes + added <= maxBufferedBytes else {
                malformed += 1
                return nil
            }
            entry.parity[offset] = packet.payload
            bufferedBytes += added
        } else {
            // Only data indices below the declared count are meaningful. Without
            // this a tiny datagram could create arbitrary UInt16 dictionary keys
            // whose metadata overhead bypassed the payload-byte budget.
            guard packet.fragmentIndex < entry.count else { malformed += 1; return nil }
            if entry.data[packet.fragmentIndex] != nil { duplicates += 1; return nil }
            guard bufferedBytes + packet.payload.count <= maxBufferedBytes else {
                malformed += 1
                return nil
            }
            entry.data[packet.fragmentIndex] = packet
            dataReceived += 1
            bufferedBytes += packet.payload.count
        }
        pending[packet.frameIndex] = entry

        if entry.data.count == Int(entry.count) {
            if let frame = complete(packet.frameIndex, entry) {
                hold(packet.frameIndex, frame, keyframe: entry.keyframe, first: entry.first, now: now)
            }
        } else {
            let missing = Int(entry.count) - entry.data.count
            if missing > 0, entry.parity.count >= missing,
               let frame = recover(packet.frameIndex, entry, missing: missing) {
                hold(packet.frameIndex, frame, keyframe: entry.keyframe, first: entry.first, now: now)
            }
        }
        return take()
    }

    /// The next frame that is allowed out, if one is waiting.
    func pull() -> Data? { take() }

    private func hold(_ index: UInt32, _ frame: Data, keyframe: Bool, first: UInt64, now: UInt64) {
        guard ready[index] == nil else { return }
        guard ready.count < maxReadyFrames, bufferedBytes + frame.count <= maxBufferedBytes else {
            // Bound the queue, not the connection. The sender will be asked
            // for a keyframe again once the assembler's normal expiry moves
            // nextExpected; no unbounded dictionary is created meanwhile.
            dropped += 1
            malformed += 1
            return
        }
        ready[index] = frame
        bufferedBytes += frame.count
        readySince[index] = now
        readyKeyframe[index] = keyframe
        readyFirst[index] = first
        // A keyframe is the only frame a decoder can start from. Skip the deltas
        // ahead of it, which are complete but belong to a reference that never
        // arrived, and start there.
        if keyframe {
            needsKeyframe = false
            if !hasEstablishedSequence || Self.isAfter(index, nextExpected) {
                skip(to: index)
            }
        }
        // A frame waiting behind a missing one starts the gap timer now, so the
        // wait is measured from when it became ready rather than from the first
        // time something happened to ask.
        if gapSince == nil, index != nextExpected { gapSince = now }
    }

    /// Moves the release point forward to `index`, dropping buffered frames
    /// below it and releasing their bytes. Used when a keyframe starts a new
    /// reference chain: the frames before it belong to a chain that can no
    /// longer be decoded, and leaving them in pending/ready leaked their bytes
    /// and kept lowestSeen below nextExpected.
    private func skip(to index: UInt32) {
        nextExpected = index
        hasEstablishedSequence = true
        // The gap timer belonged to the frame just skipped past.
        gapSince = nil
        for stale in ready.keys.filter({ Self.isBefore($0, index) }) {
            if let gone = ready.removeValue(forKey: stale) {
                bufferedBytes -= gone.count
                dropped += 1
                gated += 1
            }
            readySince.removeValue(forKey: stale)
            readyKeyframe.removeValue(forKey: stale)
            readyFirst.removeValue(forKey: stale)
        }
        for stale in pending.keys.filter({ Self.isBefore($0, index) }) {
            if let gone = pending.removeValue(forKey: stale) {
                bufferedBytes -= gone.byteCount
                // These fragments belonged to a superseded reference chain;
                // charging them to the link inflates parity and rate cuts.
                dropped += 1
                gated += 1
            }
        }
    }

    private func take() -> Data? {
        // Everything the sequence has reached is handed over. Holding frames
        // back here made a lost frame look like a dead stream: nothing was
        // released, the client's stall timer fired, and every loss became a
        // counted reset.
        while let frame = ready[nextExpected] {
            let keyframe = readyKeyframe[nextExpected] ?? false
            bufferedBytes -= frame.count
            ready.removeValue(forKey: nextExpected)
            readySince.removeValue(forKey: nextExpected)
            readyKeyframe.removeValue(forKey: nextExpected)
            let first = readyFirst.removeValue(forKey: nextExpected)
            // A delta frame cannot be decoded after a gap: the reference it
            // needs was never delivered. Drop it without releasing it as a
            // valid frame, and keep advancing until a keyframe or nothing.
            if needsKeyframe, !keyframe {
                dropped += 1
                gated += 1
                nextExpected &+= 1
                hasEstablishedSequence = true
                gapSince = nil
                continue
            }
            lastReleasedKeyframe = keyframe
            if keyframe { needsKeyframe = false }
            let now = DispatchTime.now().uptimeNanoseconds
            if let first, now > first {
                lastReleasedWaitMicros = (now &- first) / 1000
            } else {
                lastReleasedWaitMicros = 0
            }
            nextExpected &+= 1
            hasEstablishedSequence = true
            released += 1
            // The gap timer measured the wait for the frame just released.
            gapSince = nil
            return frame
        }
        return nil
    }

    private func complete(_ index: UInt32, _ entry: Entry) -> Data? {
        pending.removeValue(forKey: index)
        bufferedBytes -= entry.byteCount
        var frame = Data()
        for i in 0..<entry.count {
            guard let part = entry.data[i] else { dropped += 1; return nil }
            frame.append(part.payload)
        }
        if frame.count > Int(entry.totalBytes) { frame.removeSubrange(Int(entry.totalBytes)..<frame.count) }
        mark(index)
        return frame
    }

    /// Upper bound on Reed-Solomon elimination work per receive thread per
    /// second, counted as the sum of missing^3 per FEC block (the dominant
    /// Gauss-Jordan term). The wire controls `missing`: 256 fragment
    /// declarations with one data shard and 255 tiny parity datagrams used to
    /// force a full 255^3 inversion on every such frame. Normal loss repairs
    /// have small missing counts and cost almost nothing; one maximum-size
    /// repair still fits in the budget.
    private static let recoveryWorkBudget = 32_000_000
    private var recoveryWorkWindow: UInt64 = 0
    private var recoveryWorkUsed = 0

    private func recoveryBudgetAllows(_ work: Int, now: UInt64) -> Bool {
        if recoveryWorkWindow == 0 || now &- recoveryWorkWindow >= 1_000_000_000 {
            recoveryWorkWindow = now
            recoveryWorkUsed = 0
        }
        guard recoveryWorkUsed + work <= Self.recoveryWorkBudget else { return false }
        recoveryWorkUsed += work
        return true
    }

    private func recover(_ index: UInt32, _ entry: Entry, missing: Int) -> Data? {
        let count = Int(entry.count)
        let blockCount = (count + FEC.videoBlockSize - 1) / FEC.videoBlockSize
        // Plan each independent FEC block first: a block can only be rebuilt
        // if it has at least as many parity shards as missing data fragments.
        // Total parity from another block cannot help it.
        var plans: [Int: [Int: Data]] = [:]
        var work = 0
        for blockIndex in 0..<blockCount {
            let start = blockIndex * FEC.videoBlockSize
            let end = min(count, start + FEC.videoBlockSize)
            var missingInBlock = 0
            for position in start..<end where entry.data[UInt16(position)] == nil {
                missingInBlock += 1
            }
            guard missingInBlock > 0 else { continue }
            var parity: [Int: Data] = [:]
            let offsetBase = blockIndex * FEC.videoBlockSize
            for shard in 0..<FEC.videoBlockSize {
                if let block = entry.parity[offsetBase + shard] { parity[shard] = block }
            }
            guard missingInBlock <= parity.count else { return nil }
            let m = min(missingInBlock, 256)
            work += m * m * m
            plans[blockIndex] = parity
        }
        guard !plans.isEmpty else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        guard recoveryBudgetAllows(work, now: now) else { return nil }

        var frame = Data()
        for blockIndex in 0..<blockCount {
            let start = blockIndex * FEC.videoBlockSize
            let end = min(count, start + FEC.videoBlockSize)
            let dataCount = end - start
            if let plan = plans[blockIndex] {
                var known: [Int: Data] = [:]
                for local in 0..<dataCount {
                    if let packet = entry.data[UInt16(start + local)] { known[local] = packet.payload }
                }
                guard let blocks = try? FEC.decode(received: known, dataCount: dataCount,
                                                   parity: plan) else {
                    return nil
                }
                for block in blocks { frame.append(contentsOf: block) }
            } else {
                for local in 0..<dataCount {
                    guard let packet = entry.data[UInt16(start + local)] else { return nil }
                    frame.append(packet.payload)
                }
            }
        }
        pending.removeValue(forKey: index)
        bufferedBytes -= entry.byteCount
        if frame.count > Int(entry.totalBytes) { frame.removeSubrange(Int(entry.totalBytes)..<frame.count) }
        // Missing fragments are counted once, when recovery succeeds. A
        // failed elimination leaves the entry pending for a later parity
        // shard; counting on every attempt inflated erased repeatedly.
        erased += missing
        recovered += 1
        mark(index)
        return frame
    }

    private func mark(_ index: UInt32) {
        if recentlyCompleted.insert(index).inserted {
            completionOrder.append(index)
        }
        while completionOrder.count > 64 {
            recentlyCompleted.remove(completionOrder.removeFirst())
        }
    }

    /// Forgets everything and accepts the next frame seen as the start.
    ///
    /// This is the video equivalent of reconnecting: used when the picture has
    /// gone quiet in a way that cannot be explained by a still screen.
    func reset() {
        // Pending fragments are discarded with the broken chain; they are not
        // evidence of current link loss, so do not inflate `erased`.
        pending.removeAll()
        ready.removeAll()
        readySince.removeAll()
        readyKeyframe.removeAll()
        readyFirst.removeAll()
        recentlyCompleted.removeAll()
        completionOrder.removeAll()
        nextExpected = 0
        hasEstablishedSequence = false
        bufferedBytes = 0
        recoveryWorkWindow = 0
        recoveryWorkUsed = 0
        gapSince = nil
        needsKeyframe = true
    }

    /// Gives up on frames that will never complete, and on frames that are
    /// complete but stuck behind a gap, so the stream moves on instead of
    /// waiting forever for a frame that is never coming.
    @discardableResult
    func expireStale(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> [UInt32] {
        var expired: [UInt32] = []
        // Materialised before mutating: removing entries while iterating the
        // dictionary is not safe.
        // Expire on inactivity, not on the age of the first fragment. A
        // paced keyframe takes about a second to cross an 8 Mbps link while
        // its fragments keep arriving; measuring from `first` dropped the
        // frame at 0.25 s and rejected the rest as stale.
        let stalePending = pending
            .filter { now &- $0.value.last > ($0.value.keyframe ? maxAgeNanos : deltaTimeoutNanos) }
            .map { $0.key }
            .sorted { ($0 &- nextExpected) < ($1 &- nextExpected) }
        for index in stalePending {
            guard let entry = pending.removeValue(forKey: index) else { continue }
            bufferedBytes -= entry.byteCount
            expired.append(index)
            erased += Int(entry.count) - entry.data.count
            dropped += 1
            // The frame being waited for may be the one that never arrives. If
            // the counter does not move past it, every later frame stays held
            // and the stream stops even though frames are arriving.
            if index == nextExpected {
                nextExpected &+= 1
                hasEstablishedSequence = true
                needsKeyframe = true
                gaps += 1
                gapSince = nil
            }
        }
        if let since = readySince[nextExpected], now &- since > gapTimeoutNanos {
            if let gone = ready.removeValue(forKey: nextExpected) { bufferedBytes -= gone.count }
            readySince.removeValue(forKey: nextExpected)
            readyKeyframe.removeValue(forKey: nextExpected)
            readyFirst.removeValue(forKey: nextExpected)
            expired.append(nextExpected)
            dropped += 1
            gaps += 1
            needsKeyframe = true
            nextExpected &+= 1
            hasEstablishedSequence = true
            gapSince = nil
        }
        // The frame being waited for may simply never arrive: nothing is pending
        // for it, so nothing above expires. A gap timer ends that wait once it
        // has lasted as long as a frame is allowed to.
        if pending[nextExpected] == nil, ready[nextExpected] == nil,
           let lowest = lowestSeen, lowest != nextExpected {
            if let since = gapSince {
                if now &- since > gapTimeoutNanos {
                    // A frame given up on breaks the chain just as surely as
                    // one that expired part-way through: the next decodable
                    // picture has to be a keyframe.
                    let skipped = Int(min(lowest &- nextExpected, 1_024))
                    if skipped > 0 { dropped += skipped }
                    nextExpected = lowest
                    hasEstablishedSequence = true
                    gapSince = nil
                    needsKeyframe = true
                    gaps += 1
                }
            } else {
                gapSince = now
            }
        } else {
            gapSince = nil
        }
        return expired.sorted()
    }

    /// Lowest frame index currently buffered, used to resynchronise after a gap.
    private var lowestSeen: UInt32? {
        var best: UInt32?
        var bestDistance = UInt32.max
        for candidate in pending.keys {
            let distance = candidate &- nextExpected
            if distance < 0x8000_0000, distance < bestDistance {
                best = candidate
                bestDistance = distance
            }
        }
        for candidate in ready.keys {
            let distance = candidate &- nextExpected
            if distance < 0x8000_0000, distance < bestDistance {
                best = candidate
                bestDistance = distance
            }
        }
        return best
    }

    var pendingFrames: Int { pending.count }
    var hasBufferedFrames: Bool { !pending.isEmpty || !ready.isEmpty }
}
