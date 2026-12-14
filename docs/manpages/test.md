# NAME

test - exercise terminal features and report whether each one works

# SYNOPSIS

    test [-j | --json] [-t MS | --timeout=MS] [graphics | keyboard | mouse | screen | charset | visual | colors | text | input | bench]...

    test -h | --help | --version

As part of the multicall binary: `util-terminal test [OPTIONS]`. The standalone executable is `test`, or with a build prefix such as `-Dprogram-prefix=t`, `ttest`.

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
: Kitty graphics protocol features. Part of the default run. Checks: transmission of a PNG (`a=t`), placement of the stored image (`a=p`), placement with a crop (`x,y,w,h`), rejection of an unknown image id (a control), a second image that leaves the first in place, two images stored at once with one deleted, deletion by id (`a=d,d=I`), loading of zlib compressed data (`o=z`) and reading from shared memory (`t=s`; skipped over SSH and through tmux, and a skip there is not a failure).

The terminal sends no reply to a delete, so the deletion check deletes the image and then tries to place it: the terminal must now answer with an error. The control check shows that the terminal does reject placements of images it does not have; a terminal that answers `OK` to everything fails the control.

visual
: Checks only a person can judge. Pictures are drawn, each with a question, and you answer `y` or `n` (any other key skips that check). Four coloured blocks (is the picture drawn at all, with the right colours and alpha), a crop (only the red pixel shows), and a delete (the picture disappears after you press a key). Runs only when named, never as part of the default run. Answers that are `n` count as failures, skipped checks do not. Kitty graphics only so far.

colors
: First asks the terminal which colour is in force (DECRQSS) after setting one of the 8, a bright one, one of the 256 and a 24-bit one. Then draws the 16 colours, the 256-colour table and four 24-bit ramps, and asks whether they look right. Runs only when named.

text
: The same for bold, dim, italic, underline, blink, reverse, invisible and strikethrough, then a sheet that also shows the underline shapes, a coloured underline and overline. A FAIL here means the terminal did not register the attribute; the shapes are left to the sheet, because a terminal may draw one and still report only "underlined". A terminal that does not report attributes gets SKIP. Runs only when named.

input
: Shows each event as it arrives, as bytes and in words: keys with their modifiers and releases (Kitty keyboard protocol where the terminal has it), mouse buttons, drags and wheel (SGR reports), focus changes and paste markers. `q` or Ctrl-C ends it, as does a minute without input. Runs only when named.

screen
: Cursor and screen behaviour, each checked by doing something and asking where the cursor is (`CSI 6n`), so no person is needed: that the alternate screen (mode 1049) gives the cursor back, absolute and relative cursor moves, column and row addressing, save and restore of the cursor (`ESC 7`, `ESC 8`), tab stops every eight columns, repeat character (`CSI b`), a line feed inside and below a scroll region, reverse index at the top of a region, and autowrap on (the wrap is held in the last column, the next character goes to the next line) and off. Runs on the alternate screen, which is cleared first and left afterwards. While a wrap is pending, some terminals report the last column and some the one after it; both are accepted. Inside tmux or screen the multiplexer answers, so the result describes it (GNU screen fails four of these).

charset
: How many cells characters take, checked the same way: a letter, an accented letter, a letter with a combining accent, a box-drawing character, the ambiguous-width degree sign, half-width katakana (all one cell), a CJK ideograph and an emoji (two cells), a zero width space (none) and an emoji family joined with zero width joiners (two cells; needs grapheme clustering, mode 2027, in the terminal). A terminal that disagrees with the width tables the application uses draws columns out of line.

bench
: How fast the terminal takes video-style frames. For each of four sizes (320x180, 640x360, 960x540, 1360x768) it sends raw RGBA frames (`f=32`; at 640x360 also PNG, raw RGB and, if the terminal reads it, RGB through shared memory) under one image id, each replacing the last and shown over 40x12 cells, and after every frame asks a question the terminal answers in order (DA1), so the answer means the frame has been taken. It reports frames per second, mean and worst time per frame, from the time between starting a frame (including encoding it) and the answer. A size ends after 90 frames or about 2 seconds. A refusal of a frame is a failure. Runs only when named, draws on the screen, and is skipped inside a multiplexer, where replies are not in order. The numbers say what a player such as `vplay` can expect; they include this program's own encoding time and so are lower than the terminal alone could do.

keyboard
: Kitty keyboard protocol and input modes. Checks: push and pop of the keyboard flags (`CSI > 1 u`, `CSI < u`, read back with `CSI ? u`), and set/reset of bracketed paste (mode 2004) and focus events (mode 1004), each read back with DECRQM. Every setting is put back as it was found.

mouse
: Mouse reporting modes: set/reset of button events (mode 1000), drag events (1002), all-motion events (1003) and SGR coordinates (1006), each read back with DECRQM. Modes that were on are switched on again. No mouse input is needed or checked.

Several groups may be named in one run: each runs once, in a fixed order, and all share one report (one JSON array with `--json`). With no group, graphics, keyboard, mouse, screen and charset run; the others only when named.

# OPTIONS

-j, --json
: Write one JSON array instead of text lines: one object per check with `name`, `result` (`pass`, `fail`, `no_reply` or `skipped`) and `message`. Field names are experimental.

-t MS, --timeout=MS
: Longest silence to wait for a reply, in milliseconds (1-60000, default 500).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Standard output carries one line per check, written after the terminal has been restored. Text from the terminal's replies is untrusted; control characters are replaced with `?`.

Each line starts with a result: `PASS`, `FAIL` (the terminal answered, but not as required; the reason follows), `NONE` (it did not answer within the timeout) or `SKIP` (a check it depends on did not pass, or a person skipped it).

## Reading the results

- **`NONE` on every line.** The terminal does not answer queries at all, or the timeout is too short for a slow link (try `-t 2000`), or something between you and the terminal (tmux without `allow-passthrough`, a serial line, a pipe) swallows the queries.
- **`graphics`: `kitty transmit` fails, others `SKIP`.** The terminal does not take Kitty graphics, or refuses PNG data. Check `detect`: if `kitty png` is `unsupported` but `kitty` is `verified`, the terminal takes raw pixels only; `icat` then sends raw pixels by itself.
- **`graphics`: `rejects an unknown image id` fails.** The terminal answers `OK` to everything, so its other graphics results mean little.
- **`keyboard`: Kitty flags fail.** The terminal has no Kitty keyboard protocol. Programs fall back to the legacy keys; this is normal for xterm, GNU screen and most older terminals.
- **`screen`: the alternate screen does not give the cursor back.** Full-screen programs leave the cursor in the wrong place on exit. GNU screen does this.
- **`screen`: tab stops or repeat character fail.** The terminal does not implement those sequences as xterm does (GNU screen). Programs that use them show wrong columns or missing text.
- **`screen`: autowrap fails.** Long lines wrap early or late, or the last column cannot be used. Scroll regions that fail make editors and pagers redraw badly.
- **`charset`: width failures.** The terminal and the application disagree about how many cells a character takes, so columns drift out of line. A failing emoji family means grapheme clustering (mode 2027) is off or unsupported: `detect` shows it. Wide characters failing is the serious case; accents, combining marks and zero-width characters failing show an older width table.
- **Inside tmux or GNU screen.** The multiplexer answers the cursor and mode queries, so `screen`, `charset`, `keyboard` and `mouse` describe the multiplexer, not the terminal outside it. Run `test` outside it to test the terminal. Graphics checks go through to the terminal only with passthrough on (`set -g allow-passthrough on` in tmux).
- **`bench`.** Compare the sizes with the rate you need: a player that wants 30 frames a second must have a frame time under 33 ms. The paced lines count the frames dropped for being late.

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
    util-terminal test -j graphics keyboard mouse

# SECURITY CONSIDERATIONS

Replies are untrusted input (see OUTPUT). The TTY is put into raw mode with signals disabled and restored, discarding unread input, before the program exits, including on Ctrl-C.

# RESOURCE USAGE

Fixed buffers of a few KiB; one `/dev/tty` descriptor; no allocation.

# COMPATIBILITY

Linux (tested). Tested terminals are listed in `docs/protocols/graphics.md`. Command syntax and output are experimental.

# LIMITATIONS

- The keyboard checks use a DA1 query to end each wait. Inside tmux or screen they talk to the multiplexer, not the terminal outside.
- The check that a second image leaves the first shows that the terminal still holds both, not that the first placement stays on screen: the protocol has no way to ask. Two separate runs look the same to the terminal as one, apart from the ids chosen; reusing an id replaces the picture, as the protocol requires.
- Placement, crop and transmission are checked by the terminal's `OK` reply only; whether the picture appears correctly is not verified by the `graphics` group; the `visual` group asks a person.
- Outside a multiplexer a final DA1 query ends the wait as soon as the terminal has answered. Inside tmux the wrapped command may be answered later or never (needs `allow-passthrough on`), so the whole idle timeout is waited. Inside GNU screen the checks report NONE.

# SEE ALSO

detect(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
