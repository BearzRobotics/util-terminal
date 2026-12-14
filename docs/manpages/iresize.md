# NAME

iresize - write resized copies of images

# SYNOPSIS

    iresize (-W PX | -H PX | -p PERCENT | --exact WxH) [OPTIONS] FILE...

    iresize -h | --help | --version

As part of the multicall binary: `util-terminal iresize [OPTIONS] ...`. The standalone executable is `iresize`, or with a build prefix such as `-Dprogram-prefix=t`, `tiresize`.

# DESCRIPTION

**iresize** writes a resized copy of each image as a PNG file and prints its name. The original is never changed: the copy is named `NAME-resized.png` next to it, unless **--output** or **--output-dir** says otherwise, and a file that exists is not replaced without **--force**. When standard output is a terminal, control characters (C0, DEL and C1) and bytes that are not UTF-8 in a printed name are shown as `?`; to a pipe or a file the name is written exactly.

Give exactly one way of choosing the size. **--width** and **--height** fit the picture inside that width and height, keeping its shape; by default they only make pictures smaller (a picture already inside the box is copied as it is), and **--enlarge** lets them make it larger. **--percent** scales both sides. **--exact** gives the size and ignores the shape.

Making smaller averages the pixels each new pixel covers (transparent pixels do not darken edges); making larger interpolates bilinearly. Photos taken with the camera turned are made upright first, from the EXIF orientation. The result may have at most 100 megapixels and 65535 pixels on a side. Only PNG is written; to convert between other formats use a general tool.

# OPTIONS

-W PX, --width=PX; -H PX, --height=PX
: Fit within this width and/or height.

-p N, --percent=N
: Scale to N percent, 1 to 1000.

--exact=WxH
: Exactly this size.

-e, --enlarge
: Allow `--width`/`--height` to make the picture larger.

-o FILE, --output=FILE
: Write the single copy to FILE.

-d DIR, --output-dir=DIR
: Write copies into DIR, which must exist.

-S TEXT, --suffix=TEXT
: Suffix added to the name (default `-resized`); may not contain `/`.

-f, --force
: Replace files that exist. The original is never replaced. A result named `.jpg`, `.gif` or the like is refused, being a PNG.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

One line per copy written: its file name. Problems go to standard error.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every copy was written. |
| 1 | A file could not be read, is not an image, could not be written, or exists. |
| 2 | Invalid usage. |
| 4 | Output failed. |

# EXAMPLES

    iresize --width=800 photo.jpg

    iresize -p 50 -d small/ *.png

    iresize --exact=64x64 --force -o icon.png logo.png

# SECURITY CONSIDERATIONS

Image files are untrusted: they are decoded only in a forked child process, after an allowlist of formats and a check of the pixel count the header claims. The output name is made from the input's name and `--suffix` (no `/`), or given by you; existing files are not replaced unless asked.

# RESOURCE USAGE

The file (at most 64 MiB), the decoded picture and the result are held in memory (4 bytes per pixel each), one picture at a time.

# COMPATIBILITY

Linux. Command syntax and output are experimental. EXIF data and colour profiles are not copied to the result.

# SEE ALSO

ithumb(1), icat(1), iinfo(1), igrep(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
