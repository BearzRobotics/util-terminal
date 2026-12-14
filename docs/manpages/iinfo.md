# NAME

iinfo - display image metadata

# SYNOPSIS

    iinfo [-a | --all] [-j | --json] FILE...

    iinfo -h | --help | --version

As part of the multicall binary: `util-terminal iinfo [OPTIONS] FILE...`. The standalone executable is `iinfo`, or with a build prefix such as `-Dprogram-prefix=t`, `tiinfo`.

# DESCRIPTION

**iinfo** prints what an image file's header states: format, width and height, colour model, bits per pixel, and whether it has an alpha channel, is interlaced, progressive or animated, plus the pixel density in dpi, the animation frame count and the name of the embedded colour profile where the file states them. **No pixels are decoded**, so damaged files and files too large to decode can be inspected. A field the header does not state is left out of the text output and is `null` in JSON.

Formats: PNG, JPEG, GIF, BMP, QOI, WebP, TIFF, TGA, PCX and netpbm (PBM, PGM, PPM, PAM). For TIFF only the size of the first image is reported, and a TGA file is recognised by a plausible header because the format has no signature.

For JPEG, PNG and WebP files that carry EXIF data, **iinfo** also prints the camera (make and model), lens, time the picture was taken, exposure time, aperture, ISO, focal length, orientation, GPS position, the software that wrote the file, and the stored resolution. Fields the file does not have are left out. `FILE` of `-` reads standard input.

# ALL METADATA

With **-a**, **iinfo** also lists every piece of metadata the file carries, one `[group] key: value` line each, including keys it has no name for (custom ones). Groups: `exif` and `gps` (every tag of the main, EXIF, GPS and interoperability directories; unknown tags are `Tag 0xNNNN`), `xmp` (XMP properties; list items are joined with commas), `iptc` (IPTC-NAA datasets in a JPEG), `png` (tEXt and uncompressed iTXt text chunks, and the modification time), `jpeg` and `gif` (comments), `icc` (the profile name). Compressed PNG text (zTXt, compressed iTXt) and maker notes are not read. Values are cleaned for the terminal: control characters, C1 controls, bidirectional overrides and bad UTF-8 are replaced, and long values are cut at 2048 bytes; a file lists at most 1024 entries. In JSON the entries are a `metadata` array of `{"group","key","value"}`.

igrep(1) searches the same entries with **--meta** and **--meta-text**.

# OPTIONS

-a, --all
: List all the metadata, as described above.

-j, --json[=lines]
: Write one JSON array containing one object per file. The EXIF fields are in an `exif` object (`null` when the file has none): `make`, `model`, `lens`, `software`, `taken`, `orientation`, `exposure_seconds`, `f_number`, `iso`, `focal_length_mm`, `x_resolution`, `y_resolution`, `resolution_unit`, `gps` (`latitude`, `longitude`, `altitude`). Field names are experimental. With `=lines`, one object a line and no array (`=array` is the default).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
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

**Privacy:** photographs often carry the GPS position where they were taken, and the camera's serial-number-like details. iinfo prints what is there; check before sharing its output.


Only header bytes (and the EXIF block, which is parsed with bounds-checked reads and no pointer chasing) are interpreted, every read is bounds-checked, and no decoder runs, so a hostile image cannot reach decoding code. Header values are reported as stated and may not match the file's real content.

# RESOURCE USAGE

Only the first 256 KiB of each file is read (all of standard input, up to 64 MiB). The file size shown comes from the file system.

# COMPATIBILITY

`iinfo` is not compatible with OpenImageIO's `iinfo` (different options and output) and reads fewer formats; use `oiiotool --info` for TIFF, OpenEXR, HDR and others.

Linux (tested). Header layouts are implemented from the format specifications; only the files in the unit tests have been checked. Command syntax and output are experimental.

# LIMITATIONS

- Only the EXIF fields listed above are read; maker notes, thumbnails, XMP and IPTC are not. EXIF in TIFF or HEIC files is not supported.
- The ICC profile is named only from a PNG `iCCP` or `sRGB` chunk and a JPEG's first profile segment; BMP and WebP profiles are not read.
- GIF frame counts and transparency are read from the first 256 KiB; a longer animation shows `animated` without a count. BMP alpha and plain (non-extended) WebP alpha are not stated in the header fields read, so they show as unknown.
- A header or EXIF block lying beyond the first 256 KiB (for example a PNG `eXIf` chunk after the image data) is not found. Standard input larger than 64 MiB is refused.

# SEE ALSO

icat(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
