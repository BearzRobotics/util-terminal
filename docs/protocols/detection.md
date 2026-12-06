# Capability detection: protocols and verification status

Implemented in `src/protocol/csi/queries.zig`, `src/protocol/graphics/kitty.zig` and `src/terminal/detection/probe.zig`.

| Query | Request | Reply | Source to check | Verified against a real terminal |
|---|---|---|---|---|
| Primary Device Attributes | `CSI c` | `CSI ? Ps ; ... c` (4 = Sixel) | xterm ctlseqs | Kitty 0.45.0 |
| XTVERSION | `CSI > q` | `DCS > \| text ST` | xterm ctlseqs | Kitty 0.45.0 |
| DECRQM | `CSI ? Ps $ p` | `CSI ? Ps ; Pm $ y` | xterm ctlseqs; DEC STD 070 | Kitty 0.45.0 |
| Kitty keyboard flags | `CSI ? u` | `CSI ? flags u` | kitty keyboard protocol | Kitty 0.45.0 |
| Kitty graphics PNG query | `APC G i=32,a=q,t=d,f=100;<base64 PNG> ST` | `APC G i=32;OK ST` or an error | kitty graphics protocol (`f=100` is PNG data); added after a terminal accepted raw pixels but refused PNG | |
| Kitty graphics query | `APC G i=31,s=1,v=1,a=q,t=d,f=24;AAAA ST` | `APC G i=31;OK ST` | kitty graphics protocol (request, reply and the DA1-sentinel method match the upstream page, read 2026-12-05) | Kitty 0.45.0 |

Real-terminal results (2026-12-05, X11; `tdetect` run inside each terminal; Kitty and Ghostty also via `util-terminal detect --json`, identical):

| Terminal | XTVERSION | Kitty graphics | Sixel (DA1) | Kitty keyboard | DECRQM modes 2004/1004/1006/2026 | 2027 |
|---|---|---|---|---|---|---|
| Kitty 0.45.0 | `kitty(0.45.0)` | verified | unsupported | supported | supported | unsupported |
| Ghostty 1.3.1 | `ghostty 1.3.1` | verified | unsupported | supported | supported | supported |
| WezTerm 20240203-110809-5046fc22 | yes | verified | supported | unsupported | supported | supported |
| Konsole 25.12.3 | `Konsole 25.12.3` | verified | supported | unsupported | **no reply: unknown** | unknown |
| Alacritty | **no reply** | unsupported | unsupported | supported | supported (2026 too) | unsupported |
| XTerm 407 | `XTerm(407)` | unsupported | unsupported | unsupported | 2004/1004/1006 supported, 2026 unsupported | unsupported |
| GNOME Terminal and Ptyxis (both VTE 8400; identical results) | `VTE(8400)` | unsupported | unsupported | unsupported | supported | supported |

What this showed:

- Konsole answers DA1 but ignores every DECRQM query, though it supports bracketed paste and mouse reporting. The first version of the probe reported those as `unsupported`; it now reports `unknown` (silence about a DEC mode is not evidence). Silence is still read as `unsupported` for the Kitty graphics and Kitty keyboard queries, which is the method the Kitty documentation prescribes.
- Alacritty does not answer XTVERSION, so the terminal name is unavailable; detection of everything else is unaffected.
- In the terminals without Kitty graphics (XTerm, Alacritty, VTE), `icat` refused with exit status 5 and a message naming the missing protocol, both automatically and with `-p kitty`. In Kitty, Ghostty, WezTerm and Konsole `icat` exited 0 (what was drawn was not captured; Kitty and Ghostty display was confirmed by the maintainer).
- `-p sixel` is refused with exit 5 ("not implemented") everywhere, including WezTerm and Konsole, which advertise Sixel.
- Kitty graphics "verified" on Konsole and WezTerm is the terminal's own reply to the decode query; display there was not checked.

Multiplexers (2026-12-05, run inside Kitty 0.45.0, which supports Kitty graphics; private tmux server and a private screen session):

| Multiplexer | XTVERSION | Kitty graphics | Sixel (DA1) | Kitty keyboard | `icat` |
|---|---|---|---|---|---|
| GNU screen 4.09.01 | none | unsupported | unsupported | unsupported | exit 5, message names screen; passthrough not implemented |
| tmux 3.6, `allow-passthrough off` | `tmux 3.6` | **unknown** (the wrapped query got no reply) | supported (tmux's claim) | unsupported | auto: exit 5; message says to add `set -g allow-passthrough on`; `-p kitty` sends wrapped output that tmux discards |
| tmux 3.6, `allow-passthrough on` | `tmux 3.6` | **verified** (the real outer terminal answered) | supported (tmux's claim) | unsupported (tmux's answer) | displays the image |

How tmux passthrough works here (`src/protocol/common/passthrough.zig`): each graphics command is wrapped as `ESC P tmux ; <command with every ESC doubled> ESC \` (rule from the tmux FAQ, which also says it must be enabled with `allow-passthrough`). The outer terminal's reply to a wrapped query comes back to the program as input, but only after tmux has answered DA1 itself, so detection keeps listening for one more idle timeout when it runs inside tmux. Only the graphics query goes through the wrapper; every other answer in a tmux session describes tmux, not the terminal outside.

Findings:

- Without wrapping, the graphics query is taken by tmux as a title-setting sequence and appears in tmux's status line (`"Gi=31,s=1,v=1,a=q,t=d"`). Wrapped, it no longer does.
- tmux advertises Sixel in DA1 even though Kitty, the terminal outside, has none, so DA1 inside a multiplexer cannot be trusted as a statement about the display. A future Sixel backend must not be chosen automatically inside a multiplexer on that evidence.
- tmux does not know how tall an image is. Inside tmux `icat` therefore states an exact size in cells (`c`, `r`), sets `C=1` (cursor stays) and writes that many newlines itself. Checked by screenshot of the Kitty window: two small images, each followed by a line of text, and a small image scaled to 100 columns, were all placed correctly under the preceding text.
- **Known limitation:** a very large image sent through tmux (a 5 MB, 10000x5333 PNG, about 1700 wrapped chunks) was drawn one text row too high, over the line above it, although the cursor afterwards was correct. Not understood yet. Scaling large images down before sending (which also saves bandwidth, for example over SSH) is the likely fix and is not implemented.
- Screen has a DCS passthrough too; it is not implemented.

Not covered by these runs: dkconsole (libghostty-vt based; no graphics drawing yet), Foot (Wayland only; this session is X11), SSH, tmux inside other terminals than Kitty, a terminal that answers nothing, and the iTerm2 row (no query exists; always `unknown`).

Status of this document: apart from the Kitty graphics query (checked against the upstream page), the sequences were written from the author's recollection of the specifications and have **not** yet been checked line by line against the upstream text or run on Kitty or Ghostty. Unit tests prove the encoders and parsers agree with each other and with the byte strings above, not that terminals agree. Replace "not yet" with terminal name and version as each is tested (`util-terminal detect` on Kitty and Ghostty is the next step).

Reply semantics used:

- DA1 is the end-of-batch sentinel; silence after it means `unsupported`, silence without it means `unknown`.
- A DECRPM `Pm` of 0 is `unsupported`; 1-4 is `supported` (recognised, not exercised).
- Only the Kitty graphics query is `verified`, because the terminal must decode the pixel to answer `OK`.
