# NAME

agrep - list the audio files that match given criteria

# SYNOPSIS

    agrep [OPTION]... [FILE | DIRECTORY]...

    agrep -h | --help | --version

As part of the multicall binary: `util-terminal agrep [OPTIONS] ...`. The standalone executable is `agrep`, or with a build prefix such as `-Dprogram-prefix=t`, `tagrep`.

# DESCRIPTION

**agrep** reads the metadata of each file with the same pure Zig reader as ainfo(1) (WAV, FLAC, MP3, Ogg Vorbis and Opus) and lists those that match **all** the given criteria, like grep(1) does for text. Nothing is decoded and no other program is needed. With no operand the current directory is searched. In a directory only files with the extensions `.wav .flac .mp3 .ogg .oga .opus` are examined; a file named on the command line is always examined. Files that are not recognised audio are never listed, not even with **-v**. Symbolic links met while searching are not followed.

Text is the default output: one name per line. **-j** writes JSON for programs and for shells that pipe JSON.

# OPTIONS

-f LIST, --format=LIST
: Formats, comma separated: wav, flac, mp3, ogg (also opus, vorbis).

--codec=TEXT
: Text found in the codec name (`pcm`, `flac`, `mp3`, `vorbis`, `opus`), ignoring case.

--title=TEXT, --artist=TEXT, --album=TEXT, --genre=TEXT
: Text found in that tag, ignoring case. **--artist** also looks at the album artist. A file without the tag does not match.

--min-year=N, --max-year=N
: Year at the start of the date tag, inclusive.

--min-duration=T, --max-duration=T
: Length in seconds or `[[H:]M:]S`.

--min-rate=N, --max-rate=N, --channels=N, --min-bits=N
: Sample rate in Hz, channel count, bits per sample.

--min-bitrate=N, --max-bitrate=N, --min-size=N, --max-size=N
: Bits per second; file size in bytes with optional K, M, G suffix.

--lossless, --lossy
: Lossless codecs (PCM, FLAC) or the rest.

--cover, --no-cover, --tagged, --untagged
: Has or lacks an embedded picture, or any tag.

A file that does not state a value a criterion needs does not match it.

-r, --recursive
: Descend into directories.

-v, --invert
: List audio files that do not match.

-c, --count
: Print only the number of matching files.

-0, --null
: End each name with NUL instead of newline. Without it, control characters (C0, DEL and C1) and bytes that are not UTF-8 in names are shown as `?`.

--sort=KEY, --reverse
: Sort by `name`, `size`, `duration`, `bitrate`, `rate`, `title`, `artist`, `album` or `date`. Text keys ignore case. Files lacking the value come last in either direction; ties are ordered by name. `--reverse` needs `--sort`.

-J, --from-json
: Read the JSON array that `ainfo --json` or `agrep --json` wrote from standard input and apply the criteria to those objects. No files are opened and no operands are allowed. Unknown fields are ignored; input that is not such an array is an error (exit 2).

--meta=KEY[=TEXT]
: Any tag, custom ones included: some entry whose key is KEY and, if TEXT is given, whose value contains TEXT. Case is ignored; `*` in KEY stands for any characters; `group:KEY` also names the group (`id3`, `id3v1`, `vorbis`, `wav`, `flac`). `--meta==TEXT` accepts any key. The option can be repeated; every term must be met, each by some entry. It combines with the other criteria, and `-v` inverts the whole. **ainfo --all** shows what there is to search. Not allowed with `--from-json`.

--meta-text=TEXT
: Some value contains TEXT, ignoring case.

-j, --json[=lines]
: Write one JSON array of objects, each as `ainfo --json` writes it. With **-c**: `{"count":N,"total":true}`. Field names are experimental. With `=lines`, one object a line and no array (`=array` is the default).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Matches appear in directory order unless `--sort` is given. Diagnostics go to standard error.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | At least one file matched. |
| 1 | No file matched. |
| 2 | Invalid usage, or a file or directory could not be read (the rest is still searched). |
| 4 | Writing the output failed. |

# EXAMPLES

Lossless albums by an artist since 2010:

    agrep -r --artist='the band' --lossless --min-year=2010 ~/Music

Tracks longer than ten minutes, longest first:

    agrep -r --min-duration=10:00 --sort=duration --reverse ~/Music

Files with no tags at all:

    agrep -r --untagged ~/Music

Refine an earlier listing without reading the files again:

    ainfo -j ~/Music/*.flac > music.json
    agrep -J --genre=jazz < music.json

# SECURITY CONSIDERATIONS

Files are untrusted. Only the start (and, for Ogg, the end) of each file is read, every length is checked, and no decoder or other program runs. Names are sanitised in text output and escaped in JSON.

# RESOURCE USAGE

At most 320 KiB of file data per file; sorting keeps the matches in memory.

# COMPATIBILITY

Linux (tested). Command syntax and output are experimental.

# LIMITATIONS

- M4A, AAC and WMA are not read; use vgrep(1) for them.
- See ainfo(1) for what cannot be read from each format.
- Criteria combine with AND only.

# SEE ALSO

ainfo(1), vgrep(1), igrep(1), grep(1), find(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
