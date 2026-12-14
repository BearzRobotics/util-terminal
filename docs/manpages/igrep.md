# NAME

igrep - list the images that match given criteria

# SYNOPSIS

    igrep [OPTION]... [FILE | DIRECTORY]...

    igrep -h | --help | --version

As part of the multicall binary: `util-terminal igrep [OPTIONS] ...`. The standalone executable is `igrep`, or with a build prefix such as `-Dprogram-prefix=t`, `tigrep`.

# DESCRIPTION

**igrep** looks at the header of each file and lists those that are images matching **all** the given criteria, like grep(1) does for text. It uses the same header reader as iinfo(1) and never decodes pixels, so large collections are searched quickly and safely. With no operand the current directory is searched. A directory operand lists its direct entries; with **-r** it is searched recursively. Files that are not images are never listed, not even with **-v**. Symbolic links met while searching a directory are not followed (a link given as an operand is).

Text is the default output: one name per line. **-j** writes JSON for programs and for shells that pipe JSON.

# OPTIONS

-f LIST, --format=LIST
: Formats, comma separated: png, jpeg (jpg), gif, bmp, webp, qoi, tiff (tif), tga, pcx, netpbm (pnm, pbm, pgm, ppm, pam).

--min-width=N, --max-width=N, --min-height=N, --max-height=N
: Pixel limits, inclusive.

--min-pixels=N, --max-pixels=N
: Limits on width times height, inclusive.

--alpha, --no-alpha
: Has or lacks an alpha channel. An image whose header does not say matches neither.

--orientation=NAME
: landscape, portrait or square.

--animated, --no-animated
: Animation flag: WebP, GIF and APNG state it.

--icc=TEXT
: Text found in the embedded colour profile name (PNG iCCP or sRGB, JPEG ICC description), ignoring case. Images without a profile do not match.

--min-dpi=N, --max-dpi=N
: Horizontal pixel density in dots per inch, from PNG pHYs, JFIF or a BMP header. Images that do not state one do not match.

--min-frames=N, --max-frames=N
: Animation frame count, when the header states it (APNG, GIF, animated WebP). Counting stops at the first 256 KiB, so a long animation may have no count.

--camera=TEXT, --lens=TEXT
: EXIF: text found in "make model", or in the lens name, ignoring case.

--taken-after=DATE, --taken-before=DATE
: EXIF: taken at or after / strictly before DATE. DATE is `YYYY-MM-DD`, optionally followed by a space or `T` and `HH:MM` or `HH:MM:SS`.

--has-gps, --no-gps, --has-exif, --no-exif
: EXIF: has or lacks a GPS position, or any EXIF data.

--min-iso=N, --max-iso=N
: EXIF: ISO speed limits, inclusive.

--meta=KEY[=TEXT]
: Any metadata, custom included: some entry whose key is KEY and, if TEXT is given, whose value contains TEXT. Case is ignored; `*` in KEY stands for any characters; `group:KEY` also names the group (`png`, `xmp`, `exif`, `gps`, `iptc`, `jpeg`, `gif`, `icc`), so `xmp:dc:subject=red` and `png:*` work. `--meta==TEXT` accepts any key. The option can be repeated; every term must be met, each by some entry. **iinfo --all** shows what there is to search.

--meta-text=TEXT
: Some value in the metadata contains TEXT, ignoring case.

An image without the EXIF data an EXIF criterion needs does not match it. EXIF and metadata criteria make **igrep** read up to 256 KiB of each file instead of 4 KiB, so they are slower on large collections.

--sort=KEY, --reverse
: List the matches sorted by `name`, `size`, `width`, `height`, `pixels`, `format` or `taken` (EXIF date). Images that lack the value (no date) come last in either direction; ties are ordered by name. Sorting waits for the whole search to finish. `--reverse` needs `--sort`.

--format-string=FMT
: Print FMT for each match instead of its name: `%p` path, `%f` format, `%w` width, `%h` height, `%P` pixels, `%s` file size in bytes, `%c` colour, `%a` alpha (yes/no), `%d` dpi, `%F` frames, `%i` colour profile, `%C` camera, `%L` lens, `%t` date taken, `%I` ISO, `%%`. The escapes `\n`, `\t` and `\\` are understood. Values that are not known print as `-`. A record ends with a newline, or NUL with `-0`. Unknown `%` codes are a usage error. Not allowed with `--json`.

--duplicates, --distance=N
: Instead of the images, list groups of near-duplicate pictures among the matches (so the other criteria narrow the set first). Each picture is decoded, shrunk to 9 x 8 grey pixels and reduced to a 64-bit difference hash; pictures whose hashes differ in at most N bits (0-32, default 6) are joined into one group, transitively. Groups of two or more are printed, one name per line, with an empty line (a NUL with `-0`) after each group. With `--json` the output is an array of groups, each an array of the usual objects; with `-c`, the number of groups. Exit status 0 if any group was found. Resized, re-encoded and lightly edited copies match; crops and rotations usually do not. Decoding happens in a child process (as in `icat`); files over 64 MiB, or that cannot be decoded, are reported and left out. Cannot be combined with `--from-json`, `--sort` or `--format-string`. Slow on large collections, since every match is decoded and every pair compared.

-r, --recursive
: Descend into directories.

-J, --from-json
: Read the JSON array that `iinfo --json` or `igrep --json` wrote from standard input and apply the criteria to those objects. No files are opened, so it is fast and works on a listing made elsewhere; no operands are allowed. The output is the same as for a normal search (names, or JSON with **-j**, or a count with **-c**). Input that is not such an array is an error (exit 2). Unknown fields are ignored. Sizes are taken from the input, not from the files.

-v, --invert
: List images that do not match.

-c, --count
: Print only the number of matching images.

-0, --null
: End each name with NUL instead of newline. Without it, control characters (C0, DEL and C1) and bytes that are not UTF-8 in names are shown as `?`.

-j, --json[=lines]
: Write one JSON array of objects, each as `iinfo --json` writes it. With **-c**: `{"count":N,"total":true}`. Field names are experimental. With `=lines`, one object a line and no array (`=array` is the default).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Matches appear in directory order unless `--sort` is given. Diagnostics go to standard error.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | At least one image matched. |
| 1 | No image matched. |
| 2 | Invalid usage, or a file or directory could not be read (the rest is still searched). |
| 4 | Writing the output failed. |

# EXAMPLES

The ten largest files with their dimensions:

    igrep -r --sort=size --reverse --format-string='%s %wx%h %p' ~/Pictures | head

Large landscape PNGs and JPEGs below a directory:

    igrep -r -f png,jpg --orientation=landscape --min-width=3000 ~/Pictures

Photos from a phone in 2019 that carry a location:

    igrep -r --camera=samsung --taken-after=2019-01-01 --taken-before=2020-01-01 --has-gps ~/Pictures

Refine an earlier result without reading the files again:

    igrep -r -j --camera=samsung ~/Pictures > samsung.json
    igrep -J --has-gps < samsung.json

In a shell that pipes JSON (dksh `|>`):

    iinfo -j *.jpg |> igrep -J --min-iso=800

Images with transparency, as JSON:

    igrep -r --alpha --json .

Delete the tiny images (NUL-safe):

    igrep -r -0 --max-pixels=256 . | xargs -0 rm --

# SECURITY CONSIDERATIONS

Only header bytes (the first 4 KiB of each file, up to 256 KiB for a JPEG or when an EXIF criterion is given) are interpreted; no decoder runs. Names are sanitised in text output and escaped in JSON. Directory links are not followed, so a link cannot lead the search out of the tree.

# RESOURCE USAGE

One 256 KiB buffer, of which usually only the first 4 KiB is filled; memory for the directory walk; one file open at a time.

# COMPATIBILITY

`igrep` is not compatible with OpenImageIO's `igrep`: it filters on typed criteria, not metadata text.

Linux (tested). Command syntax and output are experimental.

# LIMITATIONS

- On a spinning disk with a cold cache the search is limited by seek time (about one read per file); a warm cache searched 10,000 files in 0.2 s.
- A JPEG whose frame header lies beyond the first 256 KiB is not recognised, and EXIF beyond the first 256 KiB (or a PNG `eXIf` chunk after the image data) is not found.
- Output is not sorted.
- Criteria combine with AND only.
- With **--from-json**, EXIF and image criteria use whatever the JSON carries; an object produced without EXIF data (for example by a plain `igrep -j` run without EXIF criteria) never matches an EXIF criterion.

# SEE ALSO

iinfo(1), icat(1), grep(1), find(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
