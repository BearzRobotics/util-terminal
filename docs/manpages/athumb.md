# NAME

athumb - show or extract the cover picture in an audio file

# SYNOPSIS

    athumb [-c COLS] [-r ROWS] FILE

    athumb -o OUTPUT FILE

    athumb -i [-j] FILE

    athumb -h | --help | --version

As part of the multicall binary: `util-terminal athumb [OPTIONS] ...`. The standalone executable is `athumb`, or with a build prefix such as `-Dprogram-prefix=t`, `tathumb`.

# DESCRIPTION

**athumb** finds the cover picture stored in an audio file's tags and shows it. It reads FLAC picture blocks, ID3v2 `APIC` frames (MP3; versions 2.2, 2.3 and 2.4, including unsynchronised tags) and `METADATA_BLOCK_PICTURE` comments (Ogg Vorbis and Opus). If the file holds several pictures, the front cover is used, otherwise the first.

On a terminal the picture is decoded (in the usual child process), turned upright if needed, shrunk to the size it will be drawn at, and drawn at most **--cols** by **--rows** cells in size, keeping its shape. It is drawn with Kitty, iTerm2 or Sixel graphics, whichever the terminal has, else made of characters (also inside tmux and screen). When standard output is not a terminal, or with **--output**, the picture's bytes are written exactly as stored in the file (JPEG or PNG), so `athumb song.flac > cover.jpg` extracts it without changing it. **--info** describes the picture and shows nothing.

# OPTIONS

-o FILE, --output=FILE
: Write the picture's bytes to FILE, or to standard output for `-`, which must not be a terminal.

-f, --force
: Let `--output` replace a file that exists. The audio file itself is never replaced.

-i, --info
: Print the picture's type (front cover, back cover and so on), the MIME type the tag gives, the format found from the bytes, their number and, when the header can be read, the size in pixels.

-j, --json
: With `--info`: one JSON object (`type`, `mime`, `format`, `bytes`, `width`, `height`). Field names are experimental.

-c N, --cols=N; -r N, --rows=N
: The most cells wide and high the picture is drawn (defaults 40 and 20).

-t MS, --timeout=MS
: Longest silence to wait for the terminal (1-60000, default 500).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

The picture on the terminal, or its bytes on standard output, or the description with `--info`. Text from the tag (the MIME type) is shown with control characters replaced by `?`.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success. |
| 1 | The file has no picture, cannot be read, or the picture cannot be decoded. |
| 2 | Invalid usage. |
| 4 | Output failed, or the terminal could not be opened. |

# EXAMPLES

    athumb album/01.flac

    athumb -o cover.jpg album/01.mp3

    athumb --info --json song.opus

# SECURITY CONSIDERATIONS

Audio files are untrusted. Tags are parsed here with every length checked against the file's size; the picture inside is not trusted either: it is decoded only in a forked child process after the format allowlist and a pixel-count check. Pictures larger than 32 MiB in an Ogg comment are ignored. The file is read whole (at most 256 MiB).

# RESOURCE USAGE

The file, plus for Ogg a decoded copy of the picture (base64 is a third larger), and for drawing the decoded pixels.

# COMPATIBILITY

Linux. Pictures in WAV, M4A, WMA and other tag formats are not read. A picture that is not PNG, JPEG, GIF, BMP, WebP, QOI, TIFF, TGA, PCX or netpbm can be extracted but not drawn.

# SEE ALSO

ainfo(1), aplay(1), icat(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
