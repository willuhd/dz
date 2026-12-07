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
//  The ratio is fixed by settings.fecOverhead. Nothing here reacts to observed
//  loss: the user says how much redundancy to carry and that is what goes out.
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

    /// Products of one coefficient with every byte value.
    ///
    /// Encoding and recovery multiply the same coefficient across a whole block,
    /// so building the row once turns two table lookups and a branch per byte
    /// into one lookup.
    static func rowTable(_ coefficient: UInt8) -> [UInt8] {
        if coefficient == 0 { return [UInt8](repeating: 0, count: 256) }
        if coefficient == 1 { return (0..<256).map { UInt8($0) } }
        let base = Int(log[Int(coefficient)])
        var table = [UInt8](repeating: 0, count: 256)
        table[0] = 0
        for value in 1..<256 {
            table[value] = exp[base + Int(log[value])]
        }
        return table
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
    case singular

    var description: String {
        switch self {
        case .tooManyErasures(let lost, let available):
            return "lost blocks with only parity available"
        case .singular:
            return "parity system is singular"
        }
    }
}

/// Systematic Reed-Solomon over the fragments of one frame.
struct FEC {
    /// Parity blocks for a frame.
    ///
    /// The ratio alone hides a cliff: at 5% a twenty-fragment frame gets one
    /// block, which repairs a single lost datagram and nothing more, so a
    /// burst that used to be covered is suddenly fatal. A floor is what makes
    /// a small ratio mean anything.
    ///
    /// The floor is bounded by the frame, though. A flat two blocks is more
    /// parity than data on a still-screen delta of two or three fragments, so
    /// the cheapest frames in the stream carried 100-300% overhead and the
    /// ratio the user set did not describe the stream at all. One parity block
    /// per two data blocks keeps the burst tolerance where a burst is likely
    /// and stops it doubling a frame that is a datagram wide.
    ///
    /// Rounded, not rounded up: twelve fragments at 10% is 1.2 blocks, and
    /// rounding that up spent a second block — 8% of the frame — on protection
    /// nobody asked for. Loss is what the adaptive overhead is there to answer.
    ///
    /// The floor is never zero, though. A frame that cannot lose one datagram
    /// is a frame whose loss breaks the reference chain, and every frame after
    /// it fails to decode until a keyframe arrives. That is hundreds of times
    /// what the parity costs, so every frame gets at least one block, and a
    /// frame big enough for a burst to be plausible gets two.
    static func parityCount(for dataBlocks: Int, overhead: Double) -> Int {
        guard dataBlocks > 0, overhead > 0 else { return 0 }
        let scaled = Int((Double(dataBlocks) * overhead).rounded())
        let floor = min(2, max(1, dataBlocks / 2))
        return min(255, max(floor, scaled))
    }

    static func pad(_ block: Data, to length: Int) -> [UInt8] {
        var out = Array(block)
        if out.count < length { out += [UInt8](repeating: 0, count: length - out.count) }
        return out
    }

    /// Parity blocks for the given data blocks. Shorter blocks are zero padded.
    static func encode(data: [Data], parity: Int) -> [Data] {
        // Evaluation points are the parity index plus one, in a byte, so there
        // can be at most 255 of them. Anything larger used to trap inside
        // UInt8(j + 1) and take the process with it.
        guard parity > 0, !data.isEmpty else { return [] }
        guard parity <= 255 else { return [] }
        let k = data.count
        let length = data.map { $0.count }.max() ?? 0
        guard length > 0 else { return [] }
        let rows = data.map { pad($0, to: length) }

        var out: [Data] = []
        out.reserveCapacity(parity)
        for j in 0..<parity {
            let x = UInt8(j + 1)
            var acc = [UInt8](repeating: 0, count: length)
            for i in 0..<k {
                let coefficient = GF256.pow(x, i)
                if coefficient == 0 { continue }
                let row = rows[i]
                let table = GF256.rowTable(coefficient)
                for b in 0..<length { acc[b] ^= table[Int(row[b])] }
            }
            out.append(Data(acc))
        }
        return out
    }

    /// Rebuilds the full set of data blocks. Indices missing from received
    /// are the erasures.
    static func decode(received: [Int: Data], dataCount: Int,
                       parity: [Int: Data]) throws -> [Data] {
        let length = (Array(received.values) + Array(parity.values)).map { $0.count }.max() ?? 0
        let missing = (0..<dataCount).filter { received[$0] == nil }

        if missing.isEmpty {
            return (0..<dataCount).map { Data(pad(received[$0]!, to: length)) }
        }
        // Only the parity that actually arrived may be used, and it has to keep
        // its own evaluation point. Treating a lost parity block as an empty one
        // solved the wrong system and produced frames that completed but held
        // garbage, which is a decoder error rather than a dropped frame.
        let available = parity.keys.sorted()
        guard missing.count <= available.count else {
            throw FECError.tooManyErasures(missing.count, available.count)
        }

        let r = missing.count
        let points = Array(available.prefix(r))
        var matrix = [[UInt8]](repeating: [UInt8](repeating: 0, count: r), count: r)
        for (row, parityIndex) in points.enumerated() {
            guard parityIndex >= 0, parityIndex < 255 else { throw FECError.tooManyErasures(missing.count, available.count) }
            let x = UInt8(parityIndex + 1)
            for (col, index) in missing.enumerated() { matrix[row][col] = GF256.pow(x, index) }
        }
        let inverse = try invert(matrix)

        var rhs = [[UInt8]](repeating: [UInt8](repeating: 0, count: length), count: r)
        for (row, parityIndex) in points.enumerated() {
            guard parityIndex >= 0, parityIndex < 255 else { throw FECError.tooManyErasures(missing.count, available.count) }
            let x = UInt8(parityIndex + 1)
            var line = pad(parity[parityIndex]!, to: length)
            for i in 0..<dataCount where received[i] != nil {
                let coefficient = GF256.pow(x, i)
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
