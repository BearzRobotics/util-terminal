// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
// WAV, FLAC and MP3 decoding to 16-bit PCM on dr_wav, dr_flac and minimp3
// (public domain / MIT-0 / CC0, see PROVENANCE.util-terminal.md).
#define DR_FLAC_NO_OGG
#define DR_WAV_IMPLEMENTATION
#define DR_FLAC_IMPLEMENTATION
#include "dr_wav.h"
#include "dr_flac.h"
#define MINIMP3_IMPLEMENTATION
#include "minimp3_ex.h"
#include "ua.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

enum kind { K_WAV, K_FLAC, K_MP3 };

struct ua_dec {
    enum kind kind;
    uint32_t channels;
    drwav wav;
    drflac *flac;
    mp3dec_ex_t mp3;
};

ua_dec *ua_dec_open(const char *path, uint32_t *rate, uint32_t *channels, uint64_t *total) {
    unsigned char head[12] = {0};
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    size_t n = fread(head, 1, sizeof head, f);
    fclose(f);
    if (n < 4) return NULL;
    ua_dec *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    if (n >= 12 && !memcmp(head, "RIFF", 4) && !memcmp(head + 8, "WAVE", 4)) {
        d->kind = K_WAV;
        if (!drwav_init_file(&d->wav, path, NULL)) { free(d); return NULL; }
        *rate = d->wav.sampleRate;
        *channels = d->channels = d->wav.channels;
        *total = d->wav.totalPCMFrameCount;
    } else if (!memcmp(head, "fLaC", 4)) {
        d->kind = K_FLAC;
        d->flac = drflac_open_file(path, NULL);
        if (!d->flac) { free(d); return NULL; }
        *rate = d->flac->sampleRate;
        *channels = d->channels = d->flac->channels;
        *total = d->flac->totalPCMFrameCount;
    } else {
        d->kind = K_MP3;
        if (mp3dec_ex_open(&d->mp3, path, 0) != 0) { free(d); return NULL; }
        if (d->mp3.info.hz == 0 || d->mp3.info.channels == 0) { mp3dec_ex_close(&d->mp3); free(d); return NULL; }
        *rate = d->mp3.info.hz;
        *channels = d->channels = d->mp3.info.channels;
        *total = d->mp3.samples / d->mp3.info.channels;
    }
    if (*channels == 0 || *channels > 8 || *rate == 0) { ua_dec_close(d); return NULL; }
    return d;
}

size_t ua_dec_read(ua_dec *d, int16_t *out, size_t frames) {
    switch (d->kind) {
    case K_WAV: return (size_t)drwav_read_pcm_frames_s16(&d->wav, frames, out);
    case K_FLAC: return (size_t)drflac_read_pcm_frames_s16(d->flac, frames, out);
    default: return mp3dec_ex_read(&d->mp3, out, frames * d->channels) / d->channels;
    }
}

void ua_dec_close(ua_dec *d) {
    if (!d) return;
    switch (d->kind) {
    case K_WAV: drwav_uninit(&d->wav); break;
    case K_FLAC: drflac_close(d->flac); break;
    default: mp3dec_ex_close(&d->mp3); break;
    }
    free(d);
}
