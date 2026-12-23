//
//  AV1Decoder.swift
//  dz
//
//  Drives dav1d in process and hands back a real frame.
//
//  One frame at a time, spread over the cores, with no lookahead: a stream has
//  to be decoded as fast as it arrives, and any read-ahead is latency handed
//  to the pointer.
//
//  dav1d reports "nothing ready yet" with EAGAIN, which is 35 on Darwin and 11
//  on Linux. Comparing against the Linux number made every not-yet-ready answer
//  look fatal, which killed the picture the moment frames arrived faster than
//  they were drained. The constant is taken from the platform now.
//

import Foundation
import CoreVideo

final class AV1Decoder {
    enum DecodeError: Error, CustomStringConvertible {
        case open(Int32)
        case send(Int32)
        case picture(Int32)
        case buffer
        case queueOverflow

        var description: String {
            switch self {
            case .open(let c): return "dav1d_open failed: " + String(c)
            case .send(let c): return "dav1d_send_data failed: " + String(c)
            case .picture(let c): return "dav1d_get_picture failed: " + String(c)
            case .buffer: return "could not copy the decoded picture"
            case .queueOverflow: return "decoder packet queue overflow"
            }
        }
    }

    /// EAGAIN as a negative code, which is how dav1d returns it.
    private static let again: Int32 = -Int32(EAGAIN)

    private var context: OpaquePointer?
    /// A packet dav1d declined to consume, retried once it has room.
    private var carry: Dav1dData?
    /// Packets waiting for room in dav1d. Bounded so a stalled decoder
    /// surfaces as an error and a keyframe request instead of silent loss.
    private var pending: [Data] = []
    private static let maxPending = 8

    private var pool: CVPixelBufferPool?
    private var pooledWidth = 0
    private var pooledHeight = 0
    private(set) var width = 0
    private(set) var height = 0

    init(threads: Int = 0) throws {
        var settings = Dav1dSettings()
        dav1d_default_settings(&settings)
        let cores = threads > 0 ? threads : ProcessInfo.processInfo.activeProcessorCount
        settings.n_threads = Int32(max(1, min(cores, 16)))
        settings.max_frame_delay = 1
        settings.all_layers = 0

        var ctx: OpaquePointer?
        let opened = dav1d_open(&ctx, &settings)
        guard opened >= 0, let ctx else { throw DecodeError.open(opened) }
        context = ctx
    }

    /// Forgets every reference frame.
    ///
    /// A stream that lost a frame cannot be decoded past it: the pictures
    /// after the gap are valid bitstream and decode into blocks and gradients
    /// without an error. That is what makes a torn picture last until the
    /// session is restarted rather than until the next keyframe.
    func reset() {
        guard let context else { return }
        dav1d_flush(context)
        pending.removeAll()
        if carry != nil {
            var held = carry!
            dav1d_data_unref(&held)
            carry = nil
        }
    }

    /// Pushes one packet and returns a decoded frame if one came out.
    func decode(_ packet: Data) throws -> CVPixelBuffer? {
        guard let context else { return nil }

        // Take anything already finished, and retry a held packet while there
        // is room for it, before deciding the queue is full.
        if let frame = try drain(context) {
            guard pending.count < Self.maxPending else { throw DecodeError.queueOverflow }
            pending.append(packet)
            return frame
        }
        guard pending.count < Self.maxPending else { throw DecodeError.queueOverflow }
        pending.append(packet)
        if carry != nil { return nil }
        guard !pending.isEmpty else { return nil }
        let next = pending.removeFirst()

        var data = Dav1dData()
        guard let raw = dav1d_data_create(&data, next.count) else {
            throw DecodeError.send(-1)
        }
        next.withUnsafeBytes { source in
            if let base = source.baseAddress {
                UnsafeMutableRawPointer(raw).copyMemory(from: base, byteCount: next.count)
            }
        }

        let sent = dav1d_send_data(context, &data)
        if sent == Self.again {
            carry = data
            return nil
        }
        if sent < 0 {
            dav1d_data_unref(&data)
            throw DecodeError.send(sent)
        }
        dav1d_data_unref(&data)
        return try drain(context)
    }

    /// One picture if there is one, offering a held packet again when there is
    /// room for it.
    private func drain(_ context: OpaquePointer) throws -> CVPixelBuffer? {
        var picture = Dav1dPicture()
        let got = dav1d_get_picture(context, &picture)
        if got == 0 {
            let frame = try copyOut(picture)
            dav1d_picture_unref(&picture)
            if carry != nil {
                var held = carry!
                let retried = dav1d_send_data(context, &held)
                if retried == Self.again {
                    // dav1d did not consume the packet: EAGAIN leaves `in`
                    // untouched. Keep the same reference in carry; unreffing
                    // `held` here would leave carry dangling and double-free
                    // it on the next retry or in reset()/deinit.
                    carry = held
                } else if retried < 0 {
                    dav1d_data_unref(&held)
                    carry = nil
                    throw DecodeError.send(retried)
                } else {
                    dav1d_data_unref(&held)
                    carry = nil
                }
            }
            return frame
        }
        if got != Self.again { throw DecodeError.picture(got) }
        return nil
    }

    /// Copies the decoded planes into a CVPixelBuffer the renderer can take.
    private func copyOut(_ picture: Dav1dPicture) throws -> CVPixelBuffer {
        let w = Int(picture.p.w)
        let h = Int(picture.p.h)
        width = w
        height = h

        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8Planar,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        // A pool, not a new surface per frame: creating one is a kernel round
        // trip and an allocation at sixty frames a second.
        if pool == nil || pooledWidth != w || pooledHeight != h {
            pool = nil
            var created: CVPixelBufferPool?
            let poolAttributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 6,
            ]
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary,
                                       attributes as CFDictionary, &created) == kCVReturnSuccess {
                pool = created
                pooledWidth = w
                pooledHeight = h
            }
        }
        var buffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        }
        if buffer == nil {
            CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                kCVPixelFormatType_420YpCbCr8Planar,
                                attributes as CFDictionary, &buffer)
        }
        guard let buffer else { throw DecodeError.buffer }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        let chromaWidth = (w + 1) / 2
        let chromaHeight = (h + 1) / 2
        let sizes = [(w, h), (chromaWidth, chromaHeight), (chromaWidth, chromaHeight)]
        // data and stride are fixed C tuples, so they are lifted into arrays.
        let sources = [picture.data.0, picture.data.1, picture.data.2]
        // stride has two entries: luma, then the one both chroma planes share.
        let strides = [picture.stride.0, picture.stride.1, picture.stride.1]

        for plane in 0..<3 {
            guard let source = sources[plane] else { continue }
            guard let destination = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
            let sourceStride = Int(strides[plane])
            let destinationStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let planeWidth = sizes[plane].0
            let planeHeight = sizes[plane].1
            let rowBytes = min(sourceStride, destinationStride, planeWidth)
            for row in 0..<planeHeight {
                let from = source.advanced(by: row * sourceStride)
                let to = destination.advanced(by: row * destinationStride)
                to.copyMemory(from: from, byteCount: rowBytes)
            }
        }
        return buffer
    }

    deinit {
        if carry != nil { var held = carry!; dav1d_data_unref(&held) }
        if context != nil { dav1d_close(&context) }
    }
}
