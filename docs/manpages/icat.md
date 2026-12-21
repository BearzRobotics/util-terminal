# NAME

icat - display images in the terminal

# SYNOPSIS

    icat [-p NAME] [-n] [--transmit=HOW] [-g [--cols=N] [--thumb=PX]] [--files-from=FILE [-0]] [-w COLS] [-H ROWS] [-t MS] [--] FILE...

    icat --clear

    icat -h | --help | --version

As part of the multicall binary: `util-terminal icat FILE...`. The standalone executable is `icat`, or with a build prefix such as `-Dprogram-prefix=t`, `ticat`.

# DESCRIPTION

**icat** shows image files inside a terminal. It probes the terminal first (see detect(1)) and uses the best way the terminal has: Kitty graphics, iTerm2 inline images, Sixel, or a picture made of characters, which any terminal with 256 colours can show.

With the Kitty protocol, PNG files are sent to the terminal undecoded (the protocol accepts them) when they are at most 8 megapixels and no larger than the terminal would show them; larger ones are decoded, shrunk and sent as raw pixels, because some terminals refuse big PNGs and a smaller picture is faster to send. JPEG, GIF (first frame only), BMP, QOI, TIFF, TGA, PCX and netpbm files are decoded first and sent as raw pixels. SVG files are drawn at their own size by `rsvg-convert`, `resvg`, `inkscape` or `magick`, the first of them that is installed (without one, SVG is not supported). WebP is recognised but not supported. The other ways scale the picture in icat itself (except that iTerm2 is given PNG, JPEG and GIF files as they are). Character pictures show two pixels a cell, in 24-bit colour when the environment says the terminal has it. Sixel is not chosen automatically inside tmux or screen, which claim it whether or not the terminal behind them has it; iTerm2 cannot be asked about and is chosen only when TERM_PROGRAM names iTerm2 or WezTerm.

# OPTIONS

-p NAME, --protocol=NAME
: `auto` (default), `kitty`, `iterm2`, `sixel` or `ansi` (characters). An explicit choice is never replaced by another: if the terminal says it lacks that protocol, icat stops with exit status 5. If the terminal merely gave no answer to the probe, an explicit choice is tried anyway.

-b HEX, --background=HEX
: Fill the see-through parts of every picture with this colour (`#rrggbb`), so that transparent pictures can be seen. A PNG is then decoded, not sent as the file.

-n, --natural
: Do not shrink large images. By default an image larger than the terminal (rows minus one, by columns) is scaled down to fit, keeping its aspect ratio; smaller images keep their own size and are never enlarged. The terminal size and cell size come from the terminal (TIOCGWINSZ); if it reports no pixel size, a cell of 9x18 pixels is assumed, so the fit is approximate. If the size cannot be read at all, nothing is scaled.

-w COLS, --width=COLS, -H ROWS, --height=ROWS
: Display size in terminal cells (1-10000). With only one given the aspect ratio is kept; with both the image is letterboxed. Default: natural size.

--transmit=HOW
: How pixels reach the terminal. `auto` (default): PNG files are sent unchanged, other formats are decoded first. `raw`: always decode and send raw RGBA pixels, even for PNG. Useful to tell whether a problem is in a terminal's PNG path or its pixel path. Only affects the Kitty protocol.

-g, --grid
: Show the files as a contact sheet: each is decoded, turned upright by its EXIF orientation, shrunk to fit a square of `--thumb` pixels and drawn on a canvas that is sent as one image. A numbered list of the names is printed under each sheet (there is no text in the picture). The sheet is as wide as the terminal; if there are more pictures than fit on one screen they are split over several sheets. Every file is decoded, so large collections take a while. Cannot be combined with `--width` or `--height`.

--cols=N, --thumb=PX
: With `--grid`: thumbnails per row (default: as many as fit, 1-1000) and the thumbnail size in pixels (16-1024, default 160).

--files-from=FILE, -0, --null
: Also read file names from FILE (`-` for standard input): one per line, or NUL separated with `-0`, as `igrep -0` writes them. Empty lines are ignored. For example: `igrep -r -0 --min-iso=800 ~/Pictures | icat -g -0 --files-from=-`.

--medium=HOW
: How decoded pixels reach the terminal: `auto` (default), `inline` (inside the escape codes), `zlib` (the same, compressed) or `shm` (a shared memory object the terminal reads). `auto` uses shared memory if the terminal reads a test object, zlib over SSH if the terminal takes a compressed test picture, and inline otherwise and through tmux or screen. An explicit `zlib` or `shm` that cannot be used ends with status 5. PNG files sent as they are (see `--transmit`) are not affected, and `--grid` sheets never use shared memory.

--clear
: Delete every image the terminal is showing. Takes no files.

-t MS, --timeout=MS
: Capability-probe silence timeout in milliseconds (1-60000, default 500).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print to standard output and exit 0.

`FILE` of `-` reads standard input. At most 64 MiB is read per input.

# OUTPUT

Graphics escape codes go to standard output, followed by a newline per image. If standard output is not a terminal, icat refuses unless `--protocol` is given. Diagnostics go to standard error.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every file was shown. |
| 1 | At least one file could not be read, was not a recognised or displayable image, or was damaged. The other files are still shown. |
| 2 | Invalid command-line usage. |
| 4 | Terminal or output I/O error, or standard output is not a terminal. |
| 5 | The protocol or medium asked for is unavailable. Nothing is written to standard output. |
| 130 | Interrupted with Ctrl-C while probing. |

# ENVIRONMENT

TERM, TERM_PROGRAM, COLORTERM, TMUX, STY, SSH_CONNECTION, SSH_TTY
: Read as hints (see detect(1)). Inside tmux or screen icat warns that images may not appear.

# EXAMPLES

    icat photo.png

    icat -w 60 a.png b.png

    curl -s https://example.org/x.png | icat -

    icat --protocol kitty image.png     # use Kitty even if the terminal did not answer

# TMUX AND SCREEN

Inside **tmux**, icat wraps every graphics command in tmux's passthrough envelope so it reaches the terminal outside tmux. tmux must allow this: add `set -g allow-passthrough on` to `tmux.conf`. Without it, `icat` draws with characters; `-p kitty` forces the attempt but tmux discards the output. Because tmux does not know how tall an image is, icat gives the image an exact size in cells and moves the cursor past it itself. Very large images (several megabytes) have been seen drawn one row too high through tmux; see LIMITATIONS.

Inside **GNU screen**, graphics protocols do not work, so `icat` draws with characters.

# SECURITY CONSIDERATIONS

File contents are sent to the terminal base64-encoded inside graphics commands, so they cannot inject escape sequences. For PNG only the signature and header are checked and the terminal decodes the data. Other formats are decoded by icat from a format allowlist after a header size check, in a child process (see LIMITATIONS). A file that crashes the decoder is reported as damaged and the remaining files are still processed.

# RESOURCE USAGE

The whole input is held in memory (at most 64 MiB), plus a 4 KiB base64 chunk buffer and an 8 KiB output buffer.

# LIMITATIONS

- A refusal by the terminal (for example a picture it cannot decode) is reported ("the terminal refused the picture", exit status 1) only when the terminal answers queries, is not behind tmux, and standard output is the terminal; elsewhere the picture may silently not appear. Each picture then costs one short round trip to the terminal.
- No more than 8 megapixels are sent for one picture, even with `--natural`.
- Through tmux, a 5 MB, 10000x5333 PNG was drawn one text row too high (small images were exact). Cause unknown; shrinking large images before sending is not implemented.
- Animation and WebP are not implemented. Sixel was checked in xterm and WezTerm, iTerm2 images in WezTerm only.
- BMP: the decoder reads only 24-bit files with a V4 or V5 header and 32-bit bitfield files; the common 40-byte-header BMP is refused with "unsupported variant".
- Pictures over 100 megapixels are refused.
- Non-PNG formats are decoded in a forked child process on Linux so a decoder crash cannot end icat; on other systems, or where fork is forbidden, decoding runs in-process (docs/decisions/0003-image-decoding.md).

# SEE ALSO

detect(1), util-terminal(1)
