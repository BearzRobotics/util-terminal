# 0005: tmux passthrough for graphics

Status: proposed (maintainer asked for it, 2026-12-05)

Context: tmux and GNU screen answer terminal queries themselves and drop graphics commands, so `icat` and `detect` could not work inside them.

Decision: wrap graphics commands for tmux (`ESC P tmux ; ... ESC \`, every ESC doubled; tmux FAQ) in one shared place, `src/protocol/common/passthrough.zig` (since decision 0014 in kitty-zig), which every protocol writer takes as a mode. `detect` wraps only the Kitty graphics query inside tmux and keeps listening after tmux's DA1 answer, because the outer terminal's reply arrives later. Inside tmux `icat` uses an explicit size in cells, `C=1`, and writes the newlines itself.

Alternatives: Unicode placeholders (`U=1`, what kitten icat uses): the image becomes ordinary text cells that tmux tracks, scrolls and clears itself. More robust, but needs the 297-entry row/column diacritics table and a placement step; not done yet. Asking the user to run `kitten`-style wrappers: not applicable.

Consequences: works for ordinary images (checked by screenshot, tmux 3.6 inside Kitty 0.45.0). Images placed this way are not tracked by tmux, so they may not survive tmux redraws or pane changes. A very large image was misplaced by one row. Screen is not supported. New protocol writers must accept a passthrough mode.
