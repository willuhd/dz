//
//  AV1Encoder.swift
//  dz
//
//  Drives SVT-AV1 in process. One frame in, packets out, on the settings the
//  session was pinned to. No adaptation: the rate controller is told a number
//  and holds it.
//

import Foundation

final class AV1Encoder {
    enum EncodeError: Error, CustomStringConvertible {
        case setup(String)
        case send(Int32)
        case packet(Int32)

        var description: String {
            switch self {
            case .setup(let why): return "encoder setup failed: \(why)"
            case .send(let code): return "encoder send failed: \(code)"
            case .packet(let code): return "encoder packet failed: \(code)"
            }
        }
    }

    private var component: UnsafeMutablePointer<EbComponentType>?
    private var pts: Int64 = 0
    /// One picture the encoder has been given and may not have finished with.
    ///
    /// The pixel buffer is only owned here when the session is not low delay.
    /// In low delay the encoder consumes a picture before the packet is handed
    /// back, so one buffer can be reused; in VBR it looks ahead, and reusing or
    /// freeing that buffer would tear the picture or free memory in use.
    private struct PendingInput {
        var header: UnsafeMutablePointer<EbBufferHeaderType>
        var planes: UnsafeMutablePointer<EbSvtIOFormat>
        var pixels: UnsafeMutableRawPointer?
    }

    private var pendingInputs: [PendingInput] = []
    /// Any other allocation that lives until teardown.
    private var allocations: [UnsafeMutableRawPointer] = []
    /// Bounds how far ahead a lookahead encoder is allowed to run.
    private let maxPendingInputs = 8
    private var inputBuffer: UnsafeMutableRawPointer?
    private var inputBufferSize = 0
    /// Constant bitrate is low delay, and low delay consumes each picture before
    /// returning, which is what makes the shared buffer safe.
    private var isLowDelay: Bool { settings.rateControl == .cbr }
    private let settings: StreamSettings

    /// SVT's quality metric: 0 = VQ, 1 = PSNR, 2 = SSIM.
    ///
    /// The library default is PSNR, and this app inherited it by never saying
    /// otherwise. PSNR is a defect metric that flatters smoothing, and nothing
    /// here is a defect detector: a stream is judged by someone watching it.
    /// --bench-quality measures both on a synthetic desktop, which is what
    /// decides this rather than taste.
    static let tune = 1
    /// Whether the encoder is told this is screen sharing content, which is
    /// what turns on the tools meant for flat areas, repeated glyphs and hard
    /// edges — the whole of a desktop.
    ///
    /// On, because it is measured: --bench-quality puts the same synthetic
    /// desktop through both and this is worth 3 dB at the same bitrate, which
    /// is the difference between text that is legible and text that is not.
    static let screenContentMode = true
    /// Seconds between the keyframes the encoder emits whether or not anyone
    /// asked for one: the floor of the recovery design, not its fast path.
    ///
    /// The fast path is `requestKeyframe`. A client that loses a frame asks over
    /// the control channel and the next picture is an intra. That request used
    /// to queue behind audio and clipboard payloads on the same stream and took
    /// 1324 ms during an 8 MB paste; both have since left it (5a7f6af,
    /// c573cebc) and the same instrument reads 8 ms. So the periodic intra is
    /// what catches a client that cannot ask at all - no control channel, a peer
    /// that has gone away - and this number is the whole of that wait.
    ///
    /// Ten seconds, measured rather than picked. At the profile this app ships
    /// (1920x1080, 75 fps, 8 Mbps CBR, preset 10, screen content on, tune PSNR)
    /// the periodic intras are 20.96% of the encoded bytes at a 5 s period and
    /// 10.47% at 10 s: 1672 -> 836 kbps of an 8 Mbps budget spent on frames
    /// that exist only to be a starting point. Measured over 4800 frames (64 s
    /// of stream) per run at each period, summing the keyframe bytes against
    /// the total. The per-intra size is the same at both (1.10-1.13 MB), so the
    /// saving is exactly the count and the share halves.
    ///
    /// A constant, not a setting. Nothing in the measurement wants another value
    /// for another profile: the cost of one intra does not depend on how often
    /// it comes, so the share is proportional to 1/period at every resolution,
    /// frame rate and bitrate the app runs at.
    ///
    /// Two things about that measurement worth knowing. SVT cannot invalidate a
    /// reference frame without an intra picture (AUDIT #4 on the board), so the
    /// periodic one cannot be removed, only spaced. And the intra it produces on
    /// `requestKeyframe` is currently crushed at this profile - measured at
    /// 2116 bytes and 8.97 dB against the 46 dB the stream holds, at every point
    /// in the GOP and with a fresh decoder, identically before this period
    /// changed. That is the request path's own defect, and until it is fixed the
    /// periodic intra here is the only refresh known to produce a usable
    /// picture.
    static let intraPeriodSeconds = 10

    init(settings: StreamSettings,
         tune: Int = AV1Encoder.tune,
         screenContentMode: Bool = AV1Encoder.screenContentMode) throws {
        self.settings = try settings.validated()

        var handle: UnsafeMutablePointer<EbComponentType>?
        var cfg = EbSvtAv1EncConfiguration()
        guard svt_av1_enc_init_handle(&handle, &cfg) == EB_ErrorNone, let handle else {
            throw EncodeError.setup("svt_av1_enc_init_handle")
        }
        self.component = handle

        cfg.source_width = UInt32(self.settings.width)
        cfg.source_height = UInt32(self.settings.height)
        cfg.frame_rate_numerator = UInt32(self.settings.frameRate)
        cfg.frame_rate_denominator = 1
        cfg.encoder_bit_depth = UInt32(EB_EIGHT_BIT.rawValue)
        cfg.encoder_color_format = EB_YUV420
        cfg.enc_mode = Int8(self.settings.preset)
        cfg.tune = UInt8(max(0, min(2, tune)))
        cfg.screen_content_mode = screenContentMode ? 1 : 0
        cfg.rate_control_mode = UInt8(self.settings.rateControl == .cbr
                                      ? SVT_AV1_RC_MODE_CBR.rawValue
                                      : SVT_AV1_RC_MODE_VBR.rawValue)
        cfg.target_bit_rate = UInt32(self.settings.bitrate)
        // Low delay has no lookahead, which CBR requires and which a desktop
        // stream wants anyway. VBR is refused in low delay by the library, so
        // it takes the random access structure and the latency that implies.
        // The P variant was deprecated in 3.x, so low delay means LOW_DELAY_B.
        let lowDelay = self.settings.rateControl == .cbr
        cfg.pred_structure = UInt8(lowDelay
                                   ? SVT_AV1_PRED_LOW_DELAY_B.rawValue
                                   : SVT_AV1_PRED_RANDOM_ACCESS.rawValue)
        // No keyframes except the periodic one. A keyframe is many times the
        // size of a delta frame, and forcing one every couple of seconds spends
        // the whole bitrate budget on that frame and starves the ones after it,
        // which is visible as a hitch and as lower quality everywhere else. The
        // client asks for one when it actually needs it, which is what a lost
        // frame is. Sunshine configures libsvtav1 the same way, with keyint=-1.
        // Never is not an option either: recovery would then depend purely on an
        // on-demand keyframe being honoured, and a client that cannot ask would
        // never recover at all. So: rarely. How rarely is measured, and the
        // reasoning is on AV1Encoder.intraPeriodSeconds.
        cfg.intra_period_length = Int32(self.settings.frameRate * AV1Encoder.intraPeriodSeconds)
        // force_key_frames is deliberately not set: the library rejects it for
        // VBR and resets it to zero for low delay, telling you to use the input
        // picture type instead, which is what requestKeyframe does.

        NSLog("dz: encoder preset %d gop %d", cfg.enc_mode, cfg.intra_period_length)
        let set = svt_av1_enc_set_parameter(handle, &cfg)
        guard set == EB_ErrorNone else { throw EncodeError.setup("set_parameter(\(set.rawValue))") }
        let started = svt_av1_enc_init(handle)
        guard started == EB_ErrorNone else { throw EncodeError.setup("init(\(started.rawValue))") }
    }

    /// Hands one frame to the encoder as three planar buffers.
    ///
    /// SVT reads chroma as two separate planes whose stride is the chroma
    /// width, so interleaved NV12 would encode as valid video with the colour
    /// planes reading from the wrong place. Planes are described explicitly and
    /// copied row by row, because a captured buffer's stride is usually wider
    /// than its width.
    func encode(luma: UnsafeRawPointer, cb: UnsafeRawPointer, cr: UnsafeRawPointer,
                yStride: Int, cbStride: Int, crStride: Int) throws -> [Data] {
        guard let component else { throw EncodeError.setup("encoder closed") }
        let w = settings.width, h = settings.height
        let chromaRows = h / 2
        let total = yStride * h + (cbStride + crStride) * chromaRows

        let hdr = UnsafeMutablePointer<EbBufferHeaderType>.allocate(capacity: 1)
        hdr.initialize(to: EbBufferHeaderType())
        let planes = UnsafeMutablePointer<EbSvtIOFormat>.allocate(capacity: 1)
        planes.initialize(to: EbSvtIOFormat())
        // Low delay finishes with a picture before returning, so one buffer is
        // reused and nothing is allocated per frame. Anything else may still be
        // holding previous pictures, so each frame gets its own.
        let reusesBuffer = isLowDelay
        if reusesBuffer, inputBuffer == nil || inputBufferSize < total {
            inputBuffer?.deallocate()
            inputBuffer = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 64)
            inputBufferSize = total
        }
        guard !reusesBuffer || inputBuffer != nil else { throw EncodeError.setup("no input buffer") }
        if !reusesBuffer, pendingInputs.count >= maxPendingInputs {
            // The encoder is a full lookahead behind, so the frame is dropped
            // rather than queued into unbounded memory.
            hdr.deallocate()
            planes.deallocate()
            return []
        }
        let packed = reusesBuffer ? inputBuffer! : UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 64)
        pendingInputs.append(PendingInput(header: hdr, planes: planes,
                                          pixels: reusesBuffer ? nil : packed))

        let copyStart = DispatchTime.now().uptimeNanoseconds
        let base = packed.assumingMemoryBound(to: UInt8.self)
        base.update(from: luma.assumingMemoryBound(to: UInt8.self), count: yStride * h)
        let cbBase = base + yStride * h
        cbBase.update(from: cb.assumingMemoryBound(to: UInt8.self), count: cbStride * chromaRows)
        let crBase = cbBase + cbStride * chromaRows
        crBase.update(from: cr.assumingMemoryBound(to: UInt8.self), count: crStride * chromaRows)

        planes.pointee.luma = base
        planes.pointee.cb = cbBase
        planes.pointee.cr = crBase
        planes.pointee.y_stride = UInt32(yStride)
        planes.pointee.cb_stride = UInt32(cbStride)
        planes.pointee.cr_stride = UInt32(crStride)

        copyNanos &+= DispatchTime.now().uptimeNanoseconds - copyStart
        hdr.pointee.size = UInt32(MemoryLayout<EbBufferHeaderType>.size)
        hdr.pointee.p_buffer = UnsafeMutableRawPointer(planes).assumingMemoryBound(to: UInt8.self)
        hdr.pointee.n_filled_len = UInt32(total)
        hdr.pointee.n_alloc_len = UInt32(total)
        hdr.pointee.pic_type = keyframeRequested ? EB_AV1_KEY_PICTURE : EB_AV1_INVALID_PICTURE
        keyframeRequested = false
        hdr.pointee.pts = pts
        pts += 1

        let sendStart = DispatchTime.now().uptimeNanoseconds
        let sent = svt_av1_enc_send_picture(component, hdr)
        sendNanos &+= DispatchTime.now().uptimeNanoseconds - sendStart
        guard sent == EB_ErrorNone else { throw EncodeError.send(sent.rawValue) }
        // In low delay the encoder takes one picture and gives one packet back
        // inside this call, so the input is finished with by the time we return.
        // Holding it any longer is what turns a 4 MB frame at 75 fps into
        // hundreds of megabytes a second of retained memory.
        let getStart = DispatchTime.now().uptimeNanoseconds
        let packet = try nextPacket(component, flushing: false)
        getNanos &+= DispatchTime.now().uptimeNanoseconds - getStart
        // Packets come back in the order the pictures went in, so one packet
        // means the oldest outstanding picture is finished. Freeing all of them
        // here released input the encoder was still reading.
        if packet != nil { releaseOldestInput() }
        return packet.map { [$0] } ?? []
    }

    /// Convenience for a converted buffer.
    func encode(frame: I420Frame) throws -> [Data] {
        try encode(luma: UnsafeRawPointer(frame.luma),
                   cb: UnsafeRawPointer(frame.cb),
                   cr: UnsafeRawPointer(frame.cr),
                   yStride: frame.lumaStride,
                   cbStride: frame.cbStride,
                   crStride: frame.crStride)
    }

    /// Convenience for a tightly packed I420 frame, used by tests.
    func encode(i420: UnsafeMutableRawPointer) throws -> [Data] {
        let w = settings.width, h = settings.height, half = UInt32(w / 2)
        let lumaBytes = w * h
        return try encode(luma: UnsafeRawPointer(i420),
                          cb: UnsafeRawPointer(i420 + lumaBytes),
                          cr: UnsafeRawPointer(i420 + lumaBytes + (w / 2) * (h / 2)),
                          yStride: w, cbStride: Int(half), crStride: Int(half))
    }

    /// Sends end of stream and drains everything still inside the encoder.
    func finish() throws -> [Data] {
        guard let component else { return [] }
        // End of stream is a header carrying the flag, not a null pointer.
        let eos = UnsafeMutablePointer<EbBufferHeaderType>.allocate(capacity: 1)
        eos.initialize(to: EbBufferHeaderType())
        eos.pointee.size = UInt32(MemoryLayout<EbBufferHeaderType>.size)
        eos.pointee.flags = UInt32(EB_BUFFERFLAG_EOS)
        eos.pointee.pic_type = EB_AV1_INVALID_PICTURE
        allocations.append(UnsafeMutableRawPointer(eos))
        _ = svt_av1_enc_send_picture(component, eos)
        var out: [Data] = []
        while let packet = try nextPacket(component, flushing: true) { out.append(packet) }
        releaseAllInputs()
        return out
    }

    /// Returns one packet, or nil when the encoder has nothing ready.
    private func nextPacket(_ component: UnsafeMutablePointer<EbComponentType>,
                            flushing: Bool) throws -> Data? {
        var packet: UnsafeMutablePointer<EbBufferHeaderType>? = nil
        let got = svt_av1_enc_get_packet(component, &packet, UInt8(flushing ? 1 : 0))
        guard got == EB_ErrorNone, packet != nil else { return nil }
        lastPacketWasKeyframe = packet!.pointee.pic_type == EB_AV1_KEY_PICTURE
        let eos = packet!.pointee.flags & UInt32(EB_BUFFERFLAG_EOS) != 0
        var data: Data? = nil
        if let buffer = packet!.pointee.p_buffer, packet!.pointee.n_filled_len > 0 {
            data = Data(bytes: buffer, count: Int(packet!.pointee.n_filled_len))
        }
        _ = svt_av1_enc_release_out_buffer(&packet)
        return eos && data == nil ? nil : data
    }

    /// Asks for the next picture to be a keyframe. The decoder needs one after
    /// a frame is lost, because every frame after a gap references something
    /// that never arrived and fails until a fresh reference point exists.
    private var keyframeRequested = false
    /// Whether the packet last handed out was a keyframe, so it can be proved
    /// that a requested one was actually produced.
    private(set) var lastPacketWasKeyframe = false
    /// Where the time goes, for the benchmark to report.
    private(set) var copyNanos: UInt64 = 0
    private(set) var sendNanos: UInt64 = 0
    private(set) var getNanos: UInt64 = 0

    func requestKeyframe() {
        keyframeRequested = true
    }

    /// Frees the picture the encoder has finished with.
    private func releaseOldestInput() {
        guard !pendingInputs.isEmpty else { return }
        let oldest = pendingInputs.removeFirst()
        oldest.header.deallocate()
        oldest.planes.deallocate()
        oldest.pixels?.deallocate()
    }

    /// Frees everything still outstanding, at end of stream or teardown.
    private func releaseAllInputs() {
        for entry in pendingInputs {
            entry.header.deallocate()
            entry.planes.deallocate()
            entry.pixels?.deallocate()
        }
        pendingInputs.removeAll(keepingCapacity: true)
        for pointer in allocations { pointer.deallocate() }
        allocations.removeAll(keepingCapacity: true)
    }

    deinit {
        releaseAllInputs()
        inputBuffer?.deallocate()
        inputBuffer = nil
        if let component {
            svt_av1_enc_deinit(component)
            svt_av1_enc_deinit_handle(component)
        }
    }
}
