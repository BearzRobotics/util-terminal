# NAME

iconvert - convert images to another format

# SYNOPSIS

    iconvert [OPTION]... FILE...

    iconvert -h | --help | --version

As part of the multicall binary: `util-terminal iconvert [OPTIONS] ...`. The standalone executable is `iconvert`, or with a build prefix such as `-Dprogram-prefix=t`, `ticonvert`.

# DESCRIPTION

**iconvert** reads an image in any format **iinfo** knows and writes it as PNG, JPEG, WebP, GIF, BMP, TIFF, QOI or PPM. The originals are never changed.

The input is decoded by util-terminal's own decoder, in a child process. PNG results are written by util-terminal itself. For the other formats **ffmpeg** is handed the decoded pixels, so it never reads the user's file.

Photographs turned by their EXIF orientation come out upright. Metadata (camera, place, date) and colour profiles are **not** copied. Without **--output**, the result is named after the input with the new extension, beside it or in **--output-dir**, and the name is printed.

# OPTIONS

-t, --to=FORMAT
: `png`, `jpg`, `webp`, `gif`, `bmp`, `tiff`, `qoi` or `ppm` (`jpeg` and `tif` also work). Default: from the name given with **--output**, else `png`.

-o, --output=FILE
: Write to FILE. One input only.

-d, --output-dir=DIR
: Write into DIR.

-q, --quality=N
: 1 to 100 for jpg and webp; higher is better and larger. Default 90.

-L, --lossless
: WebP without loss.

-b, --background=HEX
: The colour put behind see-through parts for jpg, bmp and ppm, as six hexadecimal digits. Default `ffffff`.

-f, --force
: Replace files that exist.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success. |
| 1 | Something could not be converted or written. |
| 2 | Invalid usage. |
| 3 | ffmpeg is missing. |
| 130 | Interrupted. |

With several inputs, the others are still converted when one fails.

# EXAMPLES

    iconvert -t jpg -q 80 *.png

    iconvert -o photo.webp photo.tiff

    iconvert -t jpg -b 000000 -d out logo.png

# SECURITY CONSIDERATIONS

Existing files are not replaced without **--force**, and never the input. The result is written to a temporary file beside it, which is removed if the conversion fails or is interrupted. When standard output is a terminal, control characters (C0, DEL and C1) and bytes that are not UTF-8 in a printed name are shown as `?`; to a pipe or a file the name is written exactly. Names in messages on standard error are always cleaned the same way. Files larger than 64 MiB and pictures of more than 100 megapixels are refused.

# LIMITATIONS

- An animation gives its first picture only; for video and moving GIFs see vconvert(1).
- No resizing; see iresize(1).
- The inputs are the formats this build decodes; see iinfo(1).

# SEE ALSO

iinfo(1), iresize(1), vconvert(1), pconvert(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
