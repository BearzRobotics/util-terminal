// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
// Playback of PCM through miniaudio: the data callback takes frames from a
// ring buffer that `ua_out_write` fills.
#include "miniaudio.h"
#include "ua.h"
#include <stdlib.h>
#include <time.h>
#include <string.h>

static void nap(long ms) {
    struct timespec t = { ms / 1000, (ms % 1000) * 1000000L };
    nanosleep(&t, NULL);
}

struct ua_out {
    ma_context ctx;
    int have_ctx;
    ma_device dev;
    ma_pcm_rb rb;
    uint32_t channels;
    volatile uint64_t played;
};

static void callback(ma_device *dev, void *output, const void *input, ma_uint32 frames) {
    ua_out *o = (ua_out *)dev->pUserData;
    (void)input;
    ma_uint32 done = 0;
    while (done < frames) {
        ma_uint32 want = frames - done;
        void *src;
        if (ma_pcm_rb_acquire_read(&o->rb, &want, &src) != MA_SUCCESS || want == 0) break;
        memcpy((char *)output + (size_t)done * o->channels * 2, src, (size_t)want * o->channels * 2);
        ma_pcm_rb_commit_read(&o->rb, want);
        done += want;
    }
    if (done < frames) memset((char *)output + (size_t)done * o->channels * 2, 0, (size_t)(frames - done) * o->channels * 2);
    o->played += done;
}

ua_out *ua_out_open(uint32_t rate, uint32_t channels, int use_null) {
    ua_out *o = calloc(1, sizeof *o);
    if (!o) return NULL;
    o->channels = channels;
    if (ma_pcm_rb_init(ma_format_s16, channels, rate, NULL, NULL, &o->rb) != MA_SUCCESS) { free(o); return NULL; }
    ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
    cfg.playback.format = ma_format_s16;
    cfg.playback.channels = channels;
    cfg.sampleRate = rate;
    cfg.dataCallback = callback;
    cfg.pUserData = o;
    ma_context *ctx = NULL;
    if (use_null) {
        ma_backend backends[] = { ma_backend_null };
        if (ma_context_init(backends, 1, NULL, &o->ctx) != MA_SUCCESS) goto fail;
        o->have_ctx = 1;
        ctx = &o->ctx;
    }
    if (ma_device_init(ctx, &cfg, &o->dev) != MA_SUCCESS) goto fail;
    /* Fill before starting so the first callback has something to play. */
    return o;
fail:
    if (o->have_ctx) ma_context_uninit(&o->ctx);
    ma_pcm_rb_uninit(&o->rb);
    free(o);
    return NULL;
}

size_t ua_out_write(ua_out *o, const int16_t *frames, size_t count) {
    size_t done = 0;
    int started = ma_device_is_started(&o->dev);
    while (done < count) {
        ma_uint32 want = (ma_uint32)(count - done > 4096 ? 4096 : count - done);
        void *dst;
        if (ma_pcm_rb_acquire_write(&o->rb, &want, &dst) != MA_SUCCESS || want == 0) {
            if (!started) { ma_device_start(&o->dev); started = 1; }
            nap(5);
            continue;
        }
        memcpy(dst, frames + done * o->channels, (size_t)want * o->channels * 2);
        ma_pcm_rb_commit_write(&o->rb, want);
        done += want;
    }
    if (!started) { ma_device_start(&o->dev); }
    return done;
}

uint64_t ua_out_played(ua_out *o) { return o->played; }

void ua_out_pause(ua_out *o, int paused) {
    if (paused) { if (ma_device_is_started(&o->dev)) ma_device_stop(&o->dev); }
    else if (!ma_device_is_started(&o->dev)) ma_device_start(&o->dev);
}

void ua_out_drain(ua_out *o) {
    while (ma_pcm_rb_available_read(&o->rb) > 0) nap(10);
    /* One more device period so the last frames leave the speakers. */
    nap(150);
}

void ua_out_close(ua_out *o) {
    if (!o) return;
    ma_device_uninit(&o->dev);
    if (o->have_ctx) ma_context_uninit(&o->ctx);
    ma_pcm_rb_uninit(&o->rb);
    free(o);
}
