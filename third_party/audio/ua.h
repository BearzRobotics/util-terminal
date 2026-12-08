/* SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception */
/* Plain C interface to the audio decoders and the output device, so Zig
 * declares a few extern functions and needs no C headers translated.
 *
 * Decoding (dr_wav, dr_flac, minimp3) parses untrusted files: only a child
 * process is meant to call ua_dec_*. Output (miniaudio) is given PCM only. */
#ifndef UA_H
#define UA_H
#include <stddef.h>
#include <stdint.h>

typedef struct ua_dec ua_dec;

/* Open a WAV, FLAC or MP3 file. Returns NULL if it is none of those or cannot
 * be decoded. total_frames is 0 when not known. */
ua_dec *ua_dec_open(const char *path, uint32_t *rate, uint32_t *channels, uint64_t *total_frames);
/* Read up to `frames` frames of interleaved signed 16-bit samples; 0 at the end. */
size_t ua_dec_read(ua_dec *d, int16_t *out, size_t frames);
void ua_dec_close(ua_dec *d);

typedef struct ua_out ua_out;

/* Open the default playback device (or, with use_null, miniaudio's null
 * device, which plays nothing but keeps real time). NULL on failure. */
ua_out *ua_out_open(uint32_t rate, uint32_t channels, int use_null);
/* Queue frames; blocks while the buffer is full. Returns frames queued. */
size_t ua_out_write(ua_out *o, const int16_t *frames, size_t count);
/* Frames the device has consumed so far. */
uint64_t ua_out_played(ua_out *o);
/* Wait until everything queued has been played. */
void ua_out_drain(ua_out *o);
/* Stop (1) or resume (0) the device; written frames stay queued. */
void ua_out_pause(ua_out *o, int paused);
void ua_out_close(ua_out *o);

#endif
