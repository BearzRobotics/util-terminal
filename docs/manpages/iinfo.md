# NAME

iinfo - display image metadata

# SYNOPSIS

    iinfo [-j | --json] FILE...

    iinfo --help | --version

As part of the multicall binary: `util-terminal iinfo [OPTIONS] FILE...`. The standalone executable is also named `iinfo`.

# DESCRIPTION

**iinfo** prints what an image file's header states: format, width and height, colour model, bits per pixel, and whether it has an alpha channel, is interlaced, progressive or animated. **No pixels are decoded**, so damaged files and files too large to decode can be inspected. A field the header does not state is left out of the text output and is `null` in JSON.

Formats: PNG, JPEG, GIF, BMP, QOI, WebP, and netpbm (PBM, PGM, PPM, PAM). `FILE` of `-` reads standard input.

# OPTIONS

-j, --json
: Write one JSON array containing one object per file. Field names are experimental.

--help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Text: one block of `name: value` lines per file, blocks separated by a blank line. File names are untrusted: control characters in them are replaced with `?`. JSON strings are escaped.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every file was read. |
| 1 | A file could not be read, or is not a recognised image header (the others are still printed). |
| 2 | Invalid command-line usage. |
| 4 | Writing the output failed. |

# EXAMPLES

    iinfo photo.jpg
    iinfo --json *.png | jq '.[] | select(.alpha)'

# SECURITY CONSIDERATIONS

Only header bytes are interpreted, every read is bounds-checked, and no decoder runs, so a hostile image cannot reach decoding code. Header values are reported as stated and may not match the file's real content.

# RESOURCE USAGE

The whole file is read into memory (at most 64 MiB; larger files are refused).

# COMPATIBILITY

Linux (tested). Header layouts are implemented from the format specifications; only the files in the unit tests have been checked. Command syntax and output are experimental.

# LIMITATIONS

- EXIF, ICC profiles, DPI and animation frame counts are not read yet.
- GIF transparency, BMP alpha and plain WebP alpha are not stated in the header fields read, so they show as unknown.
- A file over 64 MiB is refused even though only its header is needed.

# SEE ALSO

icat(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
