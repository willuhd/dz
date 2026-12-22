//
//  CodecBridge.h
//  dz
//
//  One C surface for the two codec libraries dz links. Swift reaches these
//  through the bridging header; nothing else in the app includes them.
//
//  Both are built from source by scripts/build-codecs.sh so the whole app is
//  reproducible from a clean checkout, and both are pinned there.
//

#pragma once

// forkpty lives here; Swift cannot reach it without a C surface.
#include <util.h>

#include <opus.h>

#include <dav1d/data.h>
#include <dav1d/dav1d.h>
#include <EbSvtAv1.h>
#include <EbSvtAv1Enc.h>

// opus_encoder_ctl is variadic, which Swift cannot call, so the few settings
// this app needs are applied here.
static inline void dz_opus_tune(OpusEncoder *enc, opus_int32 bitrate) {
    opus_encoder_ctl(enc, OPUS_SET_BITRATE(bitrate));
    // Constant bitrate, as Sunshine configures Opus. VBR lets packets expand
    // during transients, changing the packetisation latency and wire cost of
    // an interactive audio path for no benefit at these low bitrates.
    opus_encoder_ctl(enc, OPUS_SET_VBR(0));
    // The audio path already carries Reed-Solomon parity across frames; Opus
    // in-band FEC would spend bits on a second layer of redundancy and lower
    // audio quality at the same CBR rate.
    opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(0));
    opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC(0));
    opus_encoder_ctl(enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_MUSIC));
}
