//
//  FEC.swift
//  dz
//
//  Packet-level erasure coding over GF(2^8).
//
//  Datagrams are the erasure unit, not bits: the frame header says how many
//  fragments there should be, so the receiver knows exactly which ones are
//  missing. That makes this an erasure code, far simpler and cheaper than an
//  error correcting one, because there is nothing to guess.
//
//  The ratio comes from the caller: the session prices parity from the
//  profile and observed loss, and encodes exactly the parity it asks for.
//

import Foundation

/// Arithmetic in GF(256) modulo the AES polynomial, tables built once.
enum GF256 {
    static let exp: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 512)
        var x: UInt16 = 1
        for i in 0..<255 {
            table[i] = UInt8(x)
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11d }
        }
        for i in 255..<512 { table[i] = table[i - 255] }
        return table
    }()

    static let log: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        var x: UInt16 = 1
        for i in 0..<255 {
            table[Int(x)] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11d }
        }
        return table
    }()

    static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        if a == 0 || b == 0 { return 0 }
        return exp[Int(log[Int(a)]) + Int(log[Int(b)])]
    }

    /// Products of every coefficient with every byte value, computed once.
    /// The old rowTable allocated and rebuilt a 256-byte table on every call;
    /// FEC.encode called it parity×data times per frame and FEC.decode inside
    /// both elimination and every recovered block. A 1080p keyframe with 851
    /// data fragments and ~92 parity shards rebuilt the tables ~80,000 times
    /// for one frame. The whole 64 KiB multiplication matrix is immutable and
    /// shared; rowTable is now a read.
    private static let multiplicationRows: [[UInt8]] = {
        var rows = [[UInt8]](repeating: [], count: 256)
        rows[0] = [UInt8](repeating: 0, count: 256)
        for coefficient in 1..<256 {
            let base = Int(log[coefficient])
            var table = [UInt8](repeating: 0, count: 256)
            for value in 1..<256 { table[value] = exp[base + Int(log[value])] }
            rows[coefficient] = table
        }
        return rows
    }()
    static func rowTable(_ coefficient: UInt8) -> [UInt8] {
        multiplicationRows[Int(coefficient)]
    }

    static func pow(_ a: UInt8, _ n: Int) -> UInt8 {
        if n == 0 { return 1 }
        if a == 0 { return 0 }
        return exp[(Int(log[Int(a)]) * n) % 255]
    }

    static func inv(_ a: UInt8) -> UInt8 {
        precondition(a != 0, "zero has no inverse")
        return exp[255 - Int(log[Int(a)])]
    }
}

enum FECError: Error, CustomStringConvertible {
    case tooManyErasures(Int, Int)
    case tooManyDataBlocks(Int)
    case singular

    var description: String {
        switch self {
        case .tooManyErasures(let lost, let available):
            return "\(lost) lost blocks with only \(available) parity available"
        case .tooManyDataBlocks(let count):
            return "too many data blocks for one GF(256) block: " + String(count)
        case .singular:
            return "parity system is singular"
        }
    }
}

/// Systematic Reed-Solomon over the fragments of one frame.
///
/// One FEC block holds at most `blockSize` (255) data fragments: the
/// evaluation points are the parity index plus one in GF(256), whose
/// multiplicative group has order 255, so columns `i` and `i + 255` are
/// identical and a larger block is singular. Frames with more data fragments
/// are split into independent blocks by the caller (VideoFragmenter and
/// FrameAssembler); AudioBlockEncoder's blocks are four fragments.
struct FEC {
    /// Maximum data fragments in one independent Reed-Solomon block. Also the
    /// stride between blocks' parity fragment indices on the wire.
    static let blockSize = 255

    /// Data fragments per video FEC block. A 255-data block leaves room for
    /// only one parity shard, so a large keyframe split into 255-fragment
    /// blocks was protected at ~1% even when the controller asked for 10% or
    /// 50%. 128 leaves 128 parity shards of room, so every requested ratio up
    /// to 100% is expressible while the GF(256) block limit is still met.
    static let videoBlockSize = 128

    /// Parity blocks for a frame.
    ///
    /// The ratio is not a setting any more, it is a measurement: the session
    /// sizes it from the loss the link actually showed, and it changes in
    /// single blocks, so every ratio the link asks for is expressible. The old
    /// controller had two states, the profile's ratio and double it, and
    /// because parity is a whole number of blocks that doubling changed
    /// nothing at all on frames under about fifteen fragments — which is where
    /// a 1080p delta frame lives.
    ///
    /// Never zero while parity is on. A frame that cannot lose one datagram is
    /// a frame whose loss breaks the reference chain and takes every frame
    /// after it, which costs a keyframe: a hundred times the block it would
    /// have taken to avoid. Overhead of zero still means off, and is the only
    /// way to get no parity at all.
    static func parityCount(for dataBlocks: Int, overhead: Double) -> Int {
        guard dataBlocks > 0, overhead > 0 else { return 0 }
        let scaled = Int((Double(dataBlocks) * overhead).rounded(.up))
        let room = max(0, 256 - dataBlocks)
        guard room > 0 else { return 0 }
        return min(room, max(1, scaled))
    }

    static func pad(_ block: Data, to length: Int) -> [UInt8] {
        var out = Array(block)
        if out.count < length { out += [UInt8](repeating: 0, count: length - out.count) }
        return out
    }

    /// Parity blocks for the given data blocks. Shorter blocks are zero padded.
    ///
    /// `data` must fit one GF(256) block (`FEC.blockSize` entries); larger
    /// frames are split by the caller. Refusing rather than silently building
    /// a singular matrix keeps the old single-block trap out of this function.
    static func encode(data: [Data], parity: Int) -> [Data] {
        // Evaluation points are the parity index plus one, in a byte, so there
        // can be at most 255 of them. Anything larger used to trap inside
        // UInt8(j + 1) and take the process with it.
        guard parity > 0, !data.isEmpty else { return [] }
        guard parity <= 255 else { return [] }
        guard data.count <= blockSize, data.count + parity <= 256 else { return [] }
        let k = data.count
        let length = data.map { $0.count }.max() ?? 0
        guard length > 0 else { return [] }
        let rows = data.map { pad($0, to: length) }

        var out: [Data] = []
        out.reserveCapacity(parity)
        for j in 0..<parity {
            let x = UInt8(255 - j)
            var acc = [UInt8](repeating: 0, count: length)
            acc.withUnsafeMutableBufferPointer { destination in
                let accPtr = destination.baseAddress!
                for i in 0..<k {
                    let coefficient = GF256.inv(x ^ UInt8(i))
                    if coefficient == 0 { continue }
                    rows[i].withUnsafeBufferPointer { row in
                        GF256.rowTable(coefficient).withUnsafeBufferPointer { table in
                            let r = row.baseAddress!
                            let t = table.baseAddress!
                            for b in 0..<length { accPtr[b] ^= t[Int(r[b])] }
                        }
                    }
                }
            }
            out.append(Data(acc))
        }
        return out
    }

    /// Rebuilds the full set of data blocks. Indices missing from received
    /// are the erasures. `dataCount` must fit one GF(256) block.
    static func decode(received: [Int: Data], dataCount: Int,
                       parity: [Int: Data]) throws -> [Data] {
        guard dataCount <= blockSize else { throw FECError.tooManyDataBlocks(dataCount) }
        let length = (Array(received.values) + Array(parity.values)).map { $0.count }.max() ?? 0
        let missing = (0..<dataCount).filter { received[$0] == nil }

        if missing.isEmpty {
            return (0..<dataCount).map { Data(pad(received[$0]!, to: length)) }
        }
        // Only the parity that actually arrived may be used, and it has to keep
        // its own evaluation point. Treating a lost parity block as an empty one
        // solved the wrong system and produced frames that completed but held
        // garbage, which is a decoder error rather than a dropped frame.
        // Cauchy evaluation points: data symbols use 0..<dataCount and parity
        // symbols use 255 downwards, so all k+m points are distinct while
        // k+m <= 256. Any square submatrix of a Cauchy matrix is invertible,
        // which is what makes every valid erasure pattern recoverable.
        let available = parity.keys.filter { $0 >= 0 && $0 < 256 - dataCount }.sorted()
        guard missing.count <= available.count else {
            throw FECError.tooManyErasures(missing.count, available.count)
        }

        let r = missing.count
        let points = Array(available.prefix(r))
        var matrix = [[UInt8]](repeating: [UInt8](repeating: 0, count: r), count: r)
        for (row, parityIndex) in points.enumerated() {
            let x = UInt8(255 - parityIndex)
            for (col, index) in missing.enumerated() { matrix[row][col] = GF256.inv(x ^ UInt8(index)) }
        }
        let inverse = try invert(matrix)

        var rhs = [[UInt8]](repeating: [UInt8](repeating: 0, count: length), count: r)
        for (row, parityIndex) in points.enumerated() {
            let x = UInt8(255 - parityIndex)
            var line = pad(parity[parityIndex]!, to: length)
            for i in 0..<dataCount where received[i] != nil {
                let coefficient = GF256.inv(x ^ UInt8(i))
                if coefficient == 0 { continue }
                let known = pad(received[i]!, to: length)
                let table = GF256.rowTable(coefficient)
                for b in 0..<length { line[b] ^= table[Int(known[b])] }
            }
            rhs[row] = line
        }

        var out = [Data](repeating: Data(), count: dataCount)
        for i in 0..<dataCount where received[i] != nil {
            out[i] = Data(pad(received[i]!, to: length))
        }
        for (col, index) in missing.enumerated() {
            var block = [UInt8](repeating: 0, count: length)
            for row in 0..<r {
                let coefficient = inverse[col][row]
                if coefficient == 0 { continue }
                let line = rhs[row]
                let table = GF256.rowTable(coefficient)
                for b in 0..<length { block[b] ^= table[Int(line[b])] }
            }
            out[index] = Data(block)
        }
        return out
    }

    /// Gauss-Jordan inverse over GF(256).
    private static func invert(_ source: [[UInt8]]) throws -> [[UInt8]] {
        let n = source.count
        var a = source
        var inv = (0..<n).map { i in (0..<n).map { j in UInt8(i == j ? 1 : 0) } }
        for col in 0..<n {
            var pivot = col
            while pivot < n && a[pivot][col] == 0 { pivot += 1 }
            guard pivot < n else { throw FECError.singular }
            if pivot != col {
                a.swapAt(pivot, col)
                inv.swapAt(pivot, col)
            }
            let scale = GF256.inv(a[col][col])
            for j in 0..<n {
                a[col][j] = GF256.mul(a[col][j], scale)
                inv[col][j] = GF256.mul(inv[col][j], scale)
            }
            for row in 0..<n where row != col {
                let factor = a[row][col]
                if factor == 0 { continue }
                for j in 0..<n {
                    a[row][j] ^= GF256.mul(factor, a[col][j])
                    inv[row][j] ^= GF256.mul(factor, inv[col][j])
                }
            }
        }
        return inv
    }
}
