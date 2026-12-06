# Provenance

`miniaudio.h` is miniaudio v0.11.26 (2026-10-31) by David Reid, downloaded on 2026-12-05 from
https://github.com/mackron/miniaudio (`master`), sha256
`6b376c7fbb1352ba1e0e432ab66069b335ea9405e45cb6c30b97ef0f3c9c3e0e`. It is unmodified. Licence:
public domain or MIT No Attribution, your choice; the text is in `LICENSE` (copied from the end
of the header).

`miniaudio.c` is ours: it defines `MINIAUDIO_IMPLEMENTATION` with decoding, encoding, the
resource manager, the engine and the node graph disabled. Decoding is done by ffmpeg run as a
child process (docs/decisions/0007-external-media-backend.md); miniaudio only plays PCM.

Built by `build.zig` into the static library `ua` together with `third_party/audio/ua_out.c`; used by `aplay`.

Risk: miniaudio is C running in our process. It is given only PCM we produced, never a file
from the user, so it parses no untrusted input.
