# 0008: How pixels are sent to the terminal

Date: 2026-12-06. Status: accepted (the plan in `docs/ideas.md`, accepted 2026-12-05).

## Context

Decoded pictures and video frames went as base64 RGBA inside escape codes. That costs the terminal parsing time in proportion to the pixels, and costs a remote link bandwidth.

## Decision

- **RGB for opaque pictures** (`f=24`): a quarter less data. The encoder leaves the alpha bytes out as it goes, so no copy is made.
- **Shared memory** (`t=s`) when the terminal can read it, for `icat`, `vplay` and `vview`.
- **zlib** (`o=z`, fastest level) over SSH.
- **Inline** otherwise, and always through tmux or screen.
- Nothing is assumed from the terminal's name. Shared memory and zlib are each tried with a query (`a=q`) that makes the terminal load a small picture that way.
- `--medium=auto|inline|zlib|shm` overrides. An explicit choice that cannot be used is an error (as for `--protocol`).
- PNG files that fit are still sent as they are.

## Alternatives

- Temporary files (`t=t`): shared memory does the same job without touching a disk. Not implemented; worth adding only for a local terminal that takes files and not shared memory.
- Using `SSH_CONNECTION` alone to rule shared memory in or out: it misses containers, other users and other ways of being remote. The query does not.
- `shm_open` from libc: on Linux it is a file in `/dev/shm`, which `std.Io` creates directly.

## Consequences

- Linux only for shared memory; elsewhere creating the object fails and inline is used.
- Objects are created with mode 0600 and `O_EXCL`. The terminal unlinks them; we unlink after its answer as well. A program killed between the two leaves one object in `/dev/shm`.
- An object is removed only after the terminal answers (or 5 seconds of silence in `icat`, the `--timeout` value in `vplay`). A slower terminal would lose the picture.
- `icat --grid`, `iview`, `vview`'s previews and `aview` do not wait for answers per picture, so they send inline (RGB when opaque).
- `vplay`'s inline frames stay RGBA, following dkconsole's maintainers, until `test bench` there says RGB is no worse.

## Measurements

Kitty 0.45.0 and Ghostty 1.3.1 under Xvfb with software OpenGL, 2026-12-06, on a busy machine. They compare methods; they are not what real hardware does. `ttest bench`, 640x360, Debug build (frames per second):

| | RGBA inline | RGB inline | RGB shared memory |
|---|---|---|---|
| Kitty | 57 | 78 | 170 |
| Ghostty | 29 | 33 | 247 |

`tvplay -w 960` of a 30 frames/s test pattern, ReleaseFast, frames shown of 120: inline 119 (Kitty) and 25 (Ghostty); zlib 119 and 94; shared memory 119 and 119. A test pattern compresses far better than film, so the zlib figures are optimistic.
