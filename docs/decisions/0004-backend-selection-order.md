# 0004: Automatic graphics backend order

Status: accepted by the maintainer (2026-12-05)

Context: several terminals support more than one graphics protocol (WezTerm and Konsole advertise both Kitty graphics and Sixel).

Decision: `renderer.select` tries backends in this order and uses the first one that is both usable and implemented: Kitty graphics, iTerm2 inline images, Sixel, ANSI/Unicode fallback. "Usable" means the terminal is known to support the protocol (`supported` or `verified`); `unknown` is not enough. An explicit `--protocol` choice always overrides the order and is never replaced by another protocol; it is refused if the terminal says it lacks the protocol or the backend is not implemented, and attempted if the terminal merely gave no answer.

Rationale: Kitty graphics keeps pixel data intact, supports placement, deletion and sizing, and is the only protocol whose support can be verified by an active query. Sixel is lossy (palette) and has no placement control.

Consequences: today only Kitty is implemented, so a Sixel-only terminal is refused with exit status 5. The order is in `preference` in `src/protocol/graphics/renderer.zig`; changing it needs a new decision.

Open issue found by testing: tmux 3.6 advertises Sixel in its DA1 reply even when the outer terminal has none (Kitty). A future Sixel backend must treat a "supported" Sixel inside a multiplexer as unreliable (see docs/protocols/detection.md).
