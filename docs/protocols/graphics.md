# Graphics protocols

## Kitty graphics protocol

Implemented in `src/protocol/graphics/kitty.zig`. Upstream: https://sw.kovidgoyal.net/kitty/graphics-protocol/ (page text read on 2026-12-05).

| Feature | Implemented | Checked against upstream text | Tested on a real terminal |
|---|---|---|---|
| Support query (`a=q`, DA1 sentinel) | yes | yes | Kitty 0.45.0, Ghostty 1.3.1 (via icat; not run individually) |
| Transmit + display, PNG (`a=T,f=100`) | yes | yes | Kitty 0.45.0, Ghostty 1.3.1 (via icat; not run individually) |
| Chunking (`m=`, 4096-byte chunks) | yes | yes (every chunk but the last a multiple of 4; later chunks carry only `m` and `q`) | Kitty 0.45.0, Ghostty 1.3.1 (via icat; not run individually) |
| Display size (`c`, `r`), `q=2` | yes | yes | Kitty 0.45.0, Ghostty 1.3.1 (icat fit-to-window; reported by maintainer) |
| Cursor policy (`C=1`) | encoder only, unused | yes | not yet |
| Delete (`a=d,d=A`, `d=I`) | yes | yes | not yet |
| Raw RGBA (`f=32`) for decoded images | yes | yes | not yet |
| Raw RGB (`f=24`) | encoder only, unused | yes | not yet |
| tmux passthrough (wrapped commands, `allow-passthrough on`) | yes | yes (tmux FAQ, tmux(1)) | tmux 3.6 inside Kitty 0.45.0 (screenshots); large images misplaced, see detection.md |
| Compression (`o=z`), file/shared-memory transfer, cropping, z-index, animation, Unicode placeholders | no | | |

Unit tests show the encoder follows the documented chunk rules and round-trips the payload. They do not show that Kitty or Ghostty displays the image.

## Sixel, iTerm2 inline images, ANSI fallback

Not implemented. `icat` selects and refuses them explicitly (exit 5).

## `test graphics` results (2026-12-05)

Functional checks (see `docs/manpages/test.md`): transmit a 2x2 PNG (`a=t,i=7001`), place it 1x1 cells (`a=p`), place it with a 1x1 pixel crop; each is judged by the terminal's `OK` reply only.

| Environment | transmit | placement | placement + crop |
|---|---|---|---|
| Kitty 0.45.0 (3 runs) | PASS | PASS | PASS |
| Ghostty | PASS | PASS | PASS |
| XTerm | NONE | SKIP | SKIP |
| tmux 3.6 in Kitty, `allow-passthrough on` | PASS | PASS | PASS |
| tmux 3.6 in Kitty, `allow-passthrough off` | NONE | SKIP | SKIP |

Lesson recorded: a command followed by a DA1 sentinel must read through the DA1 reply even when the graphics reply came first; otherwise the stale DA1 ends the next exchange early (Kitty then showed a spurious NONE for placement).

Other terminals have not been run through `test` yet.
