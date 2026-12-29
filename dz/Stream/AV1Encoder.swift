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
    private var initialized = false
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
    private let maxPendingInputs = 32
    private var inputBuffer: UnsafeMutableRawPointer?
    private var inputBufferSize = 0
    /// Constant bitrate is low delay, and low delay consumes each picture before
    /// returning, which is what makes the shared buffer safe.
    private var isLowDelay: Bool { settings.rateControl == .cbr }
    private let settings: StreamSettings

    /// The preset this encoder is configured with, after `validated()`.
    ///
    /// The library does not echo back the preset it decides to run: it maps
    /// anything above its own ceiling down to M10 inside `enc_handle.c`
    /// (copy_api_from_app, 4266-4276) and reports that only on stderr, so a
    /// profile saying 13 encoded at 10 and nothing in dz could tell. The
    /// settings stop below that ceiling now (`StreamSettings.presetRange`), so
    /// what this says is what runs; the library's own answer is a line of the
    /// config summary it prints to stderr, and `--selftest` reads it:
    /// `SVT [config]: preset / tune / pred struct : 10 / PSNR / low delay`.
    private(set) var appliedPreset = 0

    /// SVT's quality metric: 0 = VQ, 1 = PSNR, 2 = SSIM.
    ///
    /// Kept at PSNR, the library default and the measured choice for this
    /// build; --bench-quality compares the alternatives on the synthetic
    /// desktop.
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
    /// asked for one: the outage bound, because at this build it is also the
    /// only refresh that produces a picture.
    ///
    /// Ten seconds is the measured period: at the
    /// profile this app ships (1920x1080, 75 fps, 8 Mbps CBR, preset 10, screen
    /// content on, tune PSNR) the periodic intras are 20.96% of the encoded
    /// bytes at a 5 s period and 10.47% at 10 s - 1672 -> 836 kbps of an 8 Mbps
    /// budget, 2163 -> 1098 kbps on the harder of the two synthetic sources -
    /// summing keyframe bytes against the total over 4800 frames (64 s) per run,
    /// with one 1.10-1.13 MB intra at either period, so the saving is exactly
    /// the count (.agents/tmp/p3, fdc17f9).
    ///
    /// The premise was "the request path is the fast path, so the period only
    /// bites when a request cannot be served". Measured (.agents/tmp/k1) on the
    /// unpatched library, the request was fast to ask and did not deliver a
    /// refresh: the keyframe that answered `requestKeyframe` was a genuine IDR - the packet is
    /// EB_AV1_KEY_PICTURE and a fresh dav1d decodes it alone - coded at the
    /// worst QP the rate controller allows. QP 59, 95,408 bytes, 20.88 dB
    /// against the 48.04 dB the stream holds at 1080p; QP 63, 2,132 bytes,
    /// 9.15 dB against 40.61 dB on the denser source; 26.35-28.65 dB against
    /// 52-53 at 1280x720. Climbing back takes 20-30 pictures, and on the dense
    /// source the picture collapses twice more on the way while spending 1.3 MB
    /// - more than the intra it replaced would have cost.
    ///
    /// The cause is measured, not guessed. SVT's `this_key_frame_forced` means
    /// "this intra landed on the encoder's own schedule": an off-schedule
    /// request misses that branch, falls through to `av1_rc_regulate_q` and is
    /// clamped to a `top_index` that was raised for exactly this case. The
    /// intra's budget has no pixel term, so the defect scales with pixels per
    /// bit - which is why p3 and k1 read differently at the small sizes and
    /// agree at 1080p: 46.31 dB at 640x360 (p3 read 29.4), 26-29 dB at
    /// 1280x720 (p3 read 15.5), and 2,116 bytes / 8.97 dB against 2,132 bytes /
    /// 9.15 dB on the dense 1080p run. Nearly fine at 360p, destroyed at 1080p.
    /// The packet is byte-identical at a 5 s and a 10 s period, so it pre-dates
    /// the stretch: reverting the period did not fix it, it withdrew the
    /// assumption that a request could stand in for it while the library was
    /// unpatched.
    ///
    /// The defect above was in the pinned SVT-AV1 library, and dz now carries
    /// the measured fix as scripts/svt-av1-3.1.2-on-demand-keyframe-quality.patch;
    /// scripts/build-codecs.sh applies it and rebuilds a stale
    /// library. The one line makes an off-schedule intra take the scheduled
    /// intra's rate-control branch. Measured at this profile, the requested
    /// keyframe is 993,106 bytes and 48.39 dB instead of 95,408 bytes and
    /// 20.88 dB; on the dense source it is 1,241,354 bytes at stream quality
    /// instead of 2,132 bytes at 9.15 dB. The self test asks for the picture
    /// and scores it, so a rebuild without the patch turns it red.
    ///
    /// "8 ms" was never the right frame, though. The periodic intra at this
    /// profile is 1,083,251 bytes - about 1.08 s of an 8 Mbps link once the
    /// pacer spreads it over its wire time (3f90c7b) - and a good requested
    /// intra is 1.0-1.2 s. A usable refresh cannot arrive faster than about a
    /// second here. The periodic intra is still the outage bound when a
    /// request is lost; now that a request refreshes at stream quality it can
    /// be spaced further apart without leaving a lost packet unrecoverable.
    ///
    /// The measured saving is why it is 10 s: periodic intras were 20.96% of
    /// encoded bytes at 5 s and 10.47% at 10 s on the shipped profile, 1672 ->
    /// 836 kbps of an 8 Mbps budget for the same picture quality. A lost
    /// request can now be answered by a good on-demand intra instead of the old
    /// destroyed one, so the rarer periodic refresh trades outage margin for
    /// roughly 10% more bits for the picture.
    ///
    /// A constant, not a setting. Nothing in the measurement wants another value
    /// for another profile: the cost of one intra does not depend on how often
    /// it comes, so the share is proportional to 1/period at every resolution,
    /// frame rate and bitrate the app runs at. And SVT cannot invalidate a
    /// reference frame without an intra picture (AUDIT #4 on the board), so the
    /// periodic one cannot be removed, only spaced.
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
        // `validated()` has already clamped this to `StreamSettings.presetRange`,
        // which is the highest preset this build implements, so the library's
        // silent mapping has nothing to do: a preset it would have mapped - and
        // warned about on stderr where nobody reads it - cannot reach it from a
        // valid profile, or from any profile, because validated() clamps rather
        // than throws.
        cfg.enc_mode = Int8(self.settings.preset)
        appliedPreset = self.settings.preset
        cfg.tune = UInt8(max(0, min(2, tune)))
        cfg.screen_content_mode = screenContentMode ? 1 : 0
        // Two tiles let dav1d decode the picture on two tasks instead of one;
        // fast_decode is SVT's companion setting for tiled decoding.
        cfg.tile_columns = self.settings.width >= 1280 ? 2 : 1
        cfg.tile_rows = 1
        cfg.fast_decode = 1
        cfg.rate_control_mode = UInt8(self.settings.rateControl == .cbr
                                      ? SVT_AV1_RC_MODE_CBR.rawValue
                                      : SVT_AV1_RC_MODE_VBR.rawValue)
        cfg.target_bit_rate = UInt32(self.settings.bitrate)
        // The rate controller's authority, and the buffer it corrects against.
        // Both are the same defect seen twice: a one-pass CBR encoder chooses
        // each picture from a leaky bucket and then cuts that picture's target
        // when the bucket is short - `pct_low = min(diff/one_pct_bits,
        // under_shoot_pct)`, `target -= target*pct_low/200`
        // (pass2_strategy.c:376-413). So the cut is capped at
        // under_shoot_pct/2: 12.5% at the library's default of 25 for CBR. A
        // stream that runs further over than that cap cannot be brought back,
        // because the loop saturates on every picture, forever.
        //
        // Measured (.agents/tmp/k2). 1280x720 at 60 fps, a 6 Mbps profile, every
        // capture fed in, no loss and no pacing: this encoder emits 7,134 kbps -
        // +18.9%, 14.86 kB a picture - and it does so flat: +16.2% to +21.5% in
        // every five-second window, +17.3% over the second half of the run, so
        // it is a steady state and not a hunt. That it is the loop and not the
        // picture follows from the same content at a 5 Mbps profile, which emits
        // 5,979 kbps: this encoder can put this picture inside 6 Mbps, it just
        // does not do so when it is asked for 6. Widening the cap
        // to the whole documented range, 100, is the fix: +3.9% with the default
        // bucket and +1.4% with the shallower one below, and it is inert where it
        // should be: the profiles that already fit move by at most 4% and stay on
        // the side of the profile they were on - a still desktop 558 -> 579 kbps,
        // a text page 1,602 -> 1,541, the same page at 1080p 7,863 -> 7,931.
        //
        // Quality does not pay for this, it gains. At 720p the picture is 20.76
        // dB at 6,084 kbps where the default loop spent 7,134 kbps for 19.64
        // dB: the loop was not buying quality with the excess, it was alternating
        // 143 kB pictures with 65-byte ones inside each four-picture mini-GOP,
        // and an even share of the same budget codes this content better. At
        // 1920x1080 and 75 fps the same trade is 11,775 kbps for 19.25 dB before
        // and 8,158 kbps for 18.90 dB after - 31% of the budget for a third of a
        // decibel, which is not a trade a constant bitrate is supposed to make.
        //
        // The buffer depths are the other half. They are not dz's buffer, they
        // are the decoder buffer the loop measures its deficit against:
        // `optimal_buffer_level` sets the bucket, and `critical_level =
        // optimal/8` is where the quality ceiling opens all the way
        // (rc_process.c:2163), so a 600 ms bucket is a loop gain of
        // 1/600 per millisecond of deficit. At 200 ms the same profile holds to
        // +1.4% where 600 ms holds it to +3.9%, for 0.01 dB of PSNR at 1080p.
        // A periodic intra is larger than that whole bucket (101 kB at 720p,
        // 192 kB at 1080p) and that is fine rather than a hazard: the bucket is
        // not clipped below zero, so the intra is repaid by the pictures after
        // it, which is what a CBR stream does with an intra.
        //
        // What this cannot do, and nothing inside dz can: when the content costs
        // more than the profile at the coarsest quantiser AV1 can signal, the
        // encoder emits that cost whatever it is told. At 720p60 a 35% noise
        // floor still emits 6,888 kbps against the 6 Mbps profile after this
        // change, and a 100% one emits 14,386 kbps. Those profiles need fewer
        // pixels or fewer pictures, not a better loop; `adaptive` is the only
        // knob dz has for them and it scales the encoder from the link
        // measurement, not from what the picture cost.
        //
        // CBR only. VBR reads the same field, is not the shipped mode, and is not
        // measured here, so it keeps the library's default.
        if self.settings.rateControl == .cbr {
            cfg.under_shoot_pct = 100
            cfg.starting_buffer_level_ms = 200
            cfg.optimal_buffer_level_ms = 200
            cfg.maximum_buffer_size_ms = 400
        }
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

        NSLog("dz: encoder preset M%d gop %d", appliedPreset, cfg.intra_period_length)
        let set = svt_av1_enc_set_parameter(handle, &cfg)
        guard set == EB_ErrorNone else { throw EncodeError.setup("set_parameter(\(set.rawValue))") }
        let started = svt_av1_enc_init(handle)
        guard started == EB_ErrorNone else { throw EncodeError.setup("init(\(started.rawValue))") }
        initialized = true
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
        let h = settings.height
        let chromaRows = h / 2
        let total = yStride * h + (cbStride + crStride) * chromaRows

        let hdr = UnsafeMutablePointer<EbBufferHeaderType>.allocate(capacity: 1)
        hdr.initialize(to: EbBufferHeaderType())
        let planes = UnsafeMutablePointer<EbSvtIOFormat>.allocate(capacity: 1)
        planes.initialize(to: EbSvtIOFormat())
        // Low delay finishes with a picture before returning, so one buffer is
        // reused and nothing is allocated per frame. If a previous picture is
        // still outstanding (nextPacket returned nil), reuse would overwrite a
        // buffer SVT may still read, so this frame gets its own allocation.
        if pendingInputs.count >= maxPendingInputs {
            hdr.deallocate()
            planes.deallocate()
            return []
        }
        let reusesBuffer = isLowDelay && pendingInputs.isEmpty
        if reusesBuffer, inputBuffer == nil || inputBufferSize < total {
            inputBuffer?.deallocate()
            inputBuffer = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 64)
            inputBufferSize = total
        }
        guard !reusesBuffer || inputBuffer != nil else { throw EncodeError.setup("no input buffer") }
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
        let wantedKeyframe = keyframeRequested
        hdr.pointee.pic_type = wantedKeyframe ? EB_AV1_KEY_PICTURE : EB_AV1_INVALID_PICTURE
        hdr.pointee.pts = pts

        let sendStart = DispatchTime.now().uptimeNanoseconds
        let sent = svt_av1_enc_send_picture(component, hdr)
        sendNanos &+= DispatchTime.now().uptimeNanoseconds - sendStart
        guard sent == EB_ErrorNone else {
            if let last = pendingInputs.popLast() {
                last.header.deallocate()
                last.planes.deallocate()
                last.pixels?.deallocate()
            }
            throw EncodeError.send(sent.rawValue)
        }
        if wantedKeyframe { keyframeRequested = false }
        pts += 1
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
        svt_av1_enc_release_out_buffer(&packet)
        return eos && data == nil ? nil : data
    }

    /// Asks for the next picture to be a keyframe. The decoder needs one after
    /// a frame is lost, because every frame after a gap references something
    /// that never arrived and fails until a fresh reference point exists.
    private var keyframeRequested = false
    /// Whether a keyframe request is waiting for the next picture. The host
    /// uses this to bypass cadence/identical-frame skips so a recovery request
    /// is not delayed until the screen happens to change.
    var keyframePending: Bool { keyframeRequested }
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
        if let component {
            if initialized { svt_av1_enc_deinit(component) }
            svt_av1_enc_deinit_handle(component)
        }
        releaseAllInputs()
        inputBuffer?.deallocate()
        inputBuffer = nil
    }
}
