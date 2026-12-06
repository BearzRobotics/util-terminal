# NAME

test - exercise terminal features and report whether each one works

# SYNOPSIS

    test [-j | --json] [-t MS | --timeout=MS] [graphics | keyboard | visual | bench]

    test --help | --version

As part of the multicall binary: `util-terminal test [OPTIONS]`. The standalone executable is named `ttest`.

# DESCRIPTION

**test** makes the terminal attached to the controlling TTY (`/dev/tty`) do real work and reads its reply. This differs from detect(1), which only asks what the terminal claims to support: a terminal can advertise a protocol and still fail a feature of it.

Each check prints one line:

SKIP
: Not run, because a check it depends on did not pass.

PASS
: The terminal accepted the command and said so (`OK`).

FAIL
: The terminal replied with an error. The error text follows.

NONE
: The terminal did not reply. Inside a multiplexer that discards the command this is expected; see LIMITATIONS.

Whatever a check created is deleted again. Placement checks show a one-cell image at the cursor for an instant.

## Test groups

graphics
: Kitty graphics protocol features. This is the default and, so far, the only group. Checks: transmission of a PNG (`a=t`), placement of the stored image (`a=p`), placement with a crop (`x,y,w,h`), rejection of an unknown image id (a control), two images stored at once with one deleted, deletion by id (`a=d,d=I`).

The terminal sends no reply to a delete, so the deletion check deletes the image and then tries to place it: the terminal must now answer with an error. The control check shows that the terminal does reject placements of images it does not have; a terminal that answers `OK` to everything fails the control.

visual
: Checks only a person can judge. Pictures are drawn, each with a question, and you answer `y` or `n` (any other key skips that check). Four coloured blocks (is the picture drawn at all, with the right colours and alpha), a crop (only the red pixel shows), and a delete (the picture disappears after you press a key). Runs only when named, never as part of the default run. Answers that are `n` count as failures, skipped checks do not. Kitty graphics only so far.

bench
: How fast the terminal takes video-style frames. For each of four sizes (320x180, 640x360, 960x540, 1360x768) it sends raw RGBA frames (`f=32`) under one image id, each replacing the last and shown over 40x12 cells, and after every frame asks a question the terminal answers in order (DA1), so the answer means the frame has been taken. It reports frames per second, mean and worst time per frame, from the time between starting a frame (including encoding it) and the answer. A size ends after 90 frames or about 2 seconds. A refusal of a frame is a failure. Runs only when named, draws on the screen, and is skipped inside a multiplexer, where replies are not in order. The numbers say what a player such as `vplay` can expect; they include this program's own encoding time and so are lower than the terminal alone could do.

keyboard
: Kitty keyboard protocol and input modes. Checks: push and pop of the keyboard flags (`CSI > 1 u`, `CSI < u`, read back with `CSI ? u`), and set/reset of bracketed paste (mode 2004) and focus events (mode 1004), each read back with DECRQM. Every setting is put back as it was found.

With no group, all groups run.

# OPTIONS

-j, --json
: Write one JSON array instead of text lines: one object per check with `name`, `result` (`pass`, `fail`, `no_reply` or `skipped`) and `message`. Field names are experimental.

-t MS, --timeout=MS
: Longest silence to wait for a reply, in milliseconds (1-60000, default 500).

--help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Standard output carries one line per check, written after the terminal has been restored. Text from the terminal's replies is untrusted; control characters are replaced with `?`.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every check passed. |
| 1 | A check failed or got no reply, or writing the report failed. |
| 2 | Invalid command-line usage. |
| 4 | `/dev/tty` could not be opened or read, or the platform is unsupported. |
| 130 | Interrupted with Ctrl-C. |

# EXAMPLES

    test graphics

# SECURITY CONSIDERATIONS

Replies are untrusted input (see OUTPUT). The TTY is put into raw mode with signals disabled and restored, discarding unread input, before the program exits, including on Ctrl-C.

# RESOURCE USAGE

Fixed buffers of a few KiB; one `/dev/tty` descriptor; no allocation.

# COMPATIBILITY

Linux (tested). Tested terminals are listed in `docs/protocols/graphics.md`. Command syntax and output are experimental.

# LIMITATIONS

- The keyboard checks use a DA1 query to end each wait. Inside tmux or screen they talk to the multiplexer, not the terminal outside.
- Placement, crop and transmission are checked by the terminal's `OK` reply only; whether the picture appears correctly is not verified (visual checks are planned).
- Outside a multiplexer a final DA1 query ends the wait as soon as the terminal has answered. Inside tmux the wrapped command may be answered later or never (needs `allow-passthrough on`), so the whole idle timeout is waited. Inside GNU screen the checks report NONE.

# SEE ALSO

detect(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
