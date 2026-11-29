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
    opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(enc, OPUS_SET_PACKET_LOSS_PERC(10));
    opus_encoder_ctl(enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_MUSIC));
}

// Makes one window of a process the one that accepts input, without bringing
// the application forward. Posting an event to a pid is not enough: a window
// that is not the input window may discard it, which is why a background click
// on a Finder sidebar row could report success and do nothing.
//
// GetProcessForPID is unavailable from Swift and the function itself is not in
// any public header, so both live here.
#include <dlfcn.h>
#include <ApplicationServices/ApplicationServices.h>

static inline int dz_focus_window(int pid, uint32_t wid) {
    ProcessSerialNumber psn = {0, kNoProcess};
    if (GetProcessForPID(pid, &psn) != noErr) return -1;

    typedef int32_t (*FocusFn)(const ProcessSerialNumber *, uint32_t, uint32_t);
    static FocusFn fn = 0;
    if (!fn) {
        void *handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
        if (!handle) return -2;
        fn = (FocusFn)dlsym(handle, "SLPSSetFrontProcessWithOptions");
        if (!fn) return -3;
    }
    // 0x100 is the user generated input mode.
    return fn(&psn, wid, 0x100);
}
