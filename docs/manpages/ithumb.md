# NAME

ithumb - make thumbnails in the shared thumbnail cache

# SYNOPSIS

    ithumb [-s SIZE] [-f] [-j] FILE...

    ithumb -o OUTPUT [-s SIZE | -p PIXELS] FILE

    ithumb -h | --help | --version

As part of the multicall binary: `util-terminal ithumb [OPTIONS] ...`. The standalone executable is `ithumb`, or with a build prefix such as `-Dprogram-prefix=t`, `tithumb`.

# DESCRIPTION

**ithumb** makes a thumbnail of each image and prints the path of the thumbnail file. Thumbnails go where file managers keep theirs, following the freedesktop.org Thumbnail Managing Standard: `$XDG_CACHE_HOME/thumbnails/SIZE/MD5.png` (or `~/.cache/thumbnails/...`), named by the MD5 of the file's `file://` URI, with `Thumb::URI`, `Thumb::MTime`, `Thumb::Size` and image size recorded in the PNG. A thumbnail that exists and was made from the file as it is now (same modification time) is not made again, so running `ithumb` over a folder twice is cheap, and thumbnails made by a file manager are reused as they are.

The image is decoded in a child process, turned upright by its EXIF orientation, shrunk so its longest side fits the size (never enlarged), and written as PNG, RGB when it has no transparency. The file is written under a temporary name and renamed, so a reader never sees half of it. The thumbnail folder is made with mode 0700, and each thumbnail in the cache is written with mode 0600 whatever the folder's mode and the umask, as the Thumbnail Managing Standard asks (section 6.1, Permissions). A file written with `--output` has the ordinary permissions.

# OPTIONS

-s NAME, --size=NAME
: `normal` (128 pixels), `large` (256, the default), `x-large` (512) or `xx-large` (1024).

-f, --force
: Make the thumbnail even if a current one exists, and let `--output` replace a file. The original is never replaced.

-o FILE, --output=FILE
: Write one thumbnail to FILE as a plain PNG, not into the cache. An existing file is kept unless `--force` is given, and a name ending in `.jpg`, `.gif` or the like is refused. The longest side is from `--size`, or `--pixels`.

-p N, --pixels=N
: With `--output`: the longest side, 16 to 4096.

-j, --json[=lines]
: Write one JSON array with an object per file: `file`, `result` (`made`, `current` or `failed`) and `thumbnail`. Field names are experimental. With `=lines`, one object a line and no array (`=array` is the default).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

One line per file: the path of the thumbnail. Files that fail are reported on standard error and not listed. Pipe the list to icat(1): `ithumb *.jpg | xargs -d '\n' icat`.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every thumbnail exists. |
| 1 | A file could not be read, is not an image, or its thumbnail could not be written. |
| 2 | Invalid usage. |
| 4 | The thumbnail folder cannot be used (no `HOME` or `XDG_CACHE_HOME`, or it cannot be made), or output failed. |

# EXAMPLES

    ithumb photos/*.jpg

    ithumb --size=normal --force holiday.png

    ithumb -o small.png -p 200 big.png

# SECURITY CONSIDERATIONS

Image files are untrusted: they are decoded only in a forked child process, after an allowlist of formats and a check of the pixel count the header claims (at most 100 megapixels). The thumbnail path comes from a hash, never from the file's name. Text recorded in the PNG is the URI, in which every byte except letters, digits and `-._~/` is percent-encoded.

# RESOURCE USAGE

The file (at most 64 MiB) and its decoded pixels (4 bytes each) are held in memory, one picture at a time.

# COMPATIBILITY

Linux. Only a modification-time check decides whether a thumbnail is current. The standard's failure marks (`fail/`) are not written or read, and only PNG sources the decoder supports are thumbnailed (no video, no PDF, no WebP yet).

# SEE ALSO

icat(1), iinfo(1), igrep(1), iresize(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
