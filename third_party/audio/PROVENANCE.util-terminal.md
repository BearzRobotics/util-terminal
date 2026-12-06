# Provenance

Decoders for WAV, FLAC and MP3, used by `aplay` (docs/decisions/0007-external-media-backend.md).
All are unmodified single-file C libraries, downloaded on 2026-12-06 with curl from the `master`
branches below. Their licences allow use and redistribution; the text is at the end of each
header (dr_wav, dr_flac) or in `LICENSE.minimp3`.

| File | Source | Licence | sha256 |
|---|---|---|---|
| `dr_wav.h` (v0.14.7, unreleased master) | https://github.com/mackron/dr_libs | public domain or MIT-0 | `b5e762adf507b1d7ed02bc479475b5520a80522f32fa8e25701c4279e50f5969` |
| `dr_flac.h` | https://github.com/mackron/dr_libs | public domain or MIT-0 | `bd569c910a7c465e481fd50af84e2871e81e2154e30ac510d98f953cc0d5a546` |
| `minimp3.h` | https://github.com/lieff/minimp3 | CC0 | `eb4b44812cfe77a358aa1820462cc877473a8d97206009ebecd18b60a123875a` |
| `minimp3_ex.h` | https://github.com/lieff/minimp3 | CC0 | `ec1240ad4f29961ed83a9da160fcb190ce2253b618aaae36dfbd7bab4d5eedcf` |
| `LICENSE.minimp3` | https://github.com/lieff/minimp3 | | `6a1ee543e5282cd9061881edf462e6fdab181f328da71fc2c9a6950a80e94d01` |

`ua.h`, `ua_dec.c` and `ua_out.c` are ours: a small C interface so Zig needs no translated headers.
`ua_out.c` uses `../miniaudio/miniaudio.h` (see its own PROVENANCE).

Risk: these decoders are C that parses untrusted files. `ua_dec_*` must only be called from a child
process (`src/media/audio/decode.zig` forks one); the parent receives only PCM. They are not
fuzzed here; a damaged file may crash the child, which `aplay` reports as an unreadable file.
