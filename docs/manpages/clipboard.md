# NAME

clipboard - copy and paste through the terminal

# SYNOPSIS

    clipboard copy [OPTION]... [FILE]

    clipboard paste | types | clear [OPTION]...

    clipboard -h | --help | --version

As part of the multicall binary: `util-terminal clipboard ...`. The standalone executable is `clipboard`, or with a build prefix such as `-Dprogram-prefix=t`, `tclipboard`.

# DESCRIPTION

**clipboard** asks the terminal to use its clipboard, so it reaches the clipboard of the machine you are sitting at, also over SSH, without a window system on the machine it runs on.

**copy** takes FILE, or standard input when there is none or it is `-`. **paste** writes the clipboard to standard output. **types** lists the MIME types the clipboard holds. **clear** empties it.

Two protocols are used. OSC 52 carries text only, and the terminal does not say whether a copy was taken. Kitty's protocol (OSC 5522) carries any MIME type and is answered. With **--protocol=auto** the terminal is asked whether it has Kitty's; if not, and inside tmux or screen, OSC 52 is used.

# OPTIONS

-p, --primary
: Use the primary selection instead of the clipboard.

-n, --trim-newline
: copy: leave out one final newline.

-T, --type=MIME
: Copy or paste this type instead of `text/plain`. Kitty protocol only.

-P, --protocol=NAME
: `auto` (default), `osc52` or `kitty`.

-t, --timeout=MS
: Longest silence to wait for the terminal (1-600000, default 10000; long enough to answer its question).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

**paste** writes the data unchanged to a pipe or file. To a terminal, control characters other than newline and tab, and bytes that are not UTF-8, are written as `?`. **types** writes one type per line.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Done. |
| 1 | The terminal refused, or the input could not be read. |
| 2 | Invalid usage. |
| 4 | Terminal I/O error. |
| 5 | The terminal did not answer, or cannot do what was asked. |

# EXAMPLES

    git diff | clipboard copy

    clipboard paste > notes.txt

    clipboard copy --type=image/png shot.png

# SECURITY CONSIDERATIONS

Letting programs read the clipboard lets anything printing to the terminal ask for it, so terminals ask first or refuse; that setting is the terminal's, and clipboard does not work around it. Pasted data is filtered before it reaches a terminal.

# LIMITATIONS

- Checked with Kitty 0.45 (both protocols), Ghostty, xterm (needs `allowWindowOps`) and tmux.
- Inside tmux, copying needs `set-clipboard on` or `allow-passthrough on`, and tmux ignores **clear**.
- GNU screen does not pass these requests on.
- Some terminals limit how much OSC 52 may carry. Input is limited to 32 MiB.

# SEE ALSO

detect(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
