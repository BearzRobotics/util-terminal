# NAME

vgrep - search and filter video and audio collections by their metadata

# SYNOPSIS

    vgrep [CRITERIA] [-r] [-v] [-c] [-0] [-j] [--sort=KEY [--reverse]] [FILE|DIRECTORY]...

    vgrep -J [CRITERIA] [-v] [-c] [-0] [-j] [--sort=KEY [--reverse]]

    vgrep -h | --help | --version

As part of the multicall binary: `util-terminal vgrep [OPTIONS]`. The standalone executable is `vgrep`, or with a build prefix such as `-Dprogram-prefix=t`, `tvgrep`.

# DESCRIPTION

**vgrep** lists the video and audio files whose metadata, as reported by ffprobe (part of FFmpeg, which must be installed), meets **all** the criteria given. It is the video counterpart of igrep(1): nothing is decoded or played.

With no operand it searches the current directory. In a directory it examines only files with a common media extension (mp4, m4v, mkv, webm, avi, mov, mpg, mpeg, ts, m2ts, flv, wmv, ogv, 3gp, mp3, flac, ogg, oga, opus, wav, m4a, aac, wma, aiff, aif, mka), because starting ffprobe for every file would be slow; a file named on the command line is always examined. Files that are not media are never listed, not even with `-v`. A criterion that needs a value the file does not state is not met.

# OPTIONS

--min-duration=T, --max-duration=T
: Length in seconds or `[[H:]M:]S`, inclusive.

--min-width=N, --max-width=N, --min-height=N, --max-height=N, --min-fps=N, --max-fps=N
: Properties of the first video stream. Audio-only files do not meet them.

--min-bitrate=N, --max-bitrate=N
: Overall bit rate in bits per second.

--min-size=N, --max-size=N
: Size in bytes as the container states it; the suffixes K, M and G (powers of 1024) are accepted.

--orientation=NAME
: `landscape`, `portrait` or `square`, from the first video stream.

--video-codec=TEXT, --audio-codec=TEXT
: Text found in the codec name of a video or audio stream, ignoring case (for example `h264`, `hevc`, `opus`).

--container=TEXT, --title=TEXT
: Text in the container name (`matroska`, `mov`) or in the `title` tag, ignoring case.

--language=CODE
: A stream whose language tag is exactly CODE, ignoring case (for example `eng`).

--video, --no-video, --audio, --no-audio, --subtitles, --no-subtitles, --chapters, --no-chapters
: Has or lacks a stream of that kind, or chapters.

-r, --recursive
: Descend into directories. Symbolic links are not followed.

-v, --invert
: List the media files that do **not** meet the criteria.

-c, --count
: Print only the number of matching files.

-0, --null
: End each name with a NUL byte instead of a newline, for `xargs -0`. Without it, control characters in names are shown as `?`.

--sort=KEY, --reverse
: Sort by `name`, `size`, `duration`, `width`, `height` or `bitrate`. Files without the value come last in either direction; ties are ordered by name. Sorting waits for the whole search to finish.

--meta=KEY[=TEXT]
: Any tag, custom ones included: some entry whose key is KEY and, if TEXT is given, whose value contains TEXT. Case is ignored; `*` in KEY stands for any characters; `group:KEY` also names the group (`format`, `stream0`, ..., `chapter0`, ...). `--meta==TEXT` accepts any key. The option can be repeated; every term must be met, each by some entry. It combines with the other criteria, and `-v` inverts the whole. **vinfo --all** shows what there is to search. Not allowed with `--from-json`.

--meta-text=TEXT
: Some value contains TEXT, ignoring case.

-j, --json[=lines]
: Write a JSON array of objects, one per match, as vinfo(1) writes them; with `-c`, `{"count":N,"total":true}`. With `=lines`, one object a line and no array (`=array` is the default).

-J, --from-json
: Read the JSON that `vinfo --json` or `vgrep --json` wrote from standard input instead of searching, and apply the criteria to those objects. No operands; no file is opened and ffprobe is not needed.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Display help or version information and exit.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | At least one file matched. |
| 1 | No file matched. |
| 2 | Invalid usage, or a file or directory could not be read. |
| 3 | ffprobe is not installed. |
| 4 | Writing the output failed. |

# EXAMPLES

Films over an hour in 4K or larger, longest first:

    vgrep -r --min-duration=1:00:00 --min-width=3840 --sort=duration --reverse ~/Videos

Files with no audio track:

    vgrep -r --video --no-audio ~/Videos

Filter earlier output without starting ffprobe again:

    vinfo --json *.mkv > all.json
    vgrep -J --video-codec=hevc --language=jpn < all.json

# SECURITY CONSIDERATIONS

All media parsing is done by ffprobe in a separate process, one file at a time, limited in time (60 seconds) and output size (4 MiB). File names are given to it as `file:` URLs with only the file protocol allowed, so a name cannot make it open a network address or another file. See vinfo(1).

# RESOURCE USAGE

One ffprobe process per examined file, one after the other. A large collection takes time proportional to its size; use `vinfo --json` once and `vgrep -J` to refine.

# COMPATIBILITY

Linux (tested with FFmpeg 8.0). Command syntax and output are experimental.

# LIMITATIONS

- Only the first video stream counts for size, frame rate and orientation; cover-art streams in audio files count as video streams.
- No built-in container reader: without ffprobe nothing can be searched (`-J` still works).
- Extensions not in the list are skipped in directories.

# SEE ALSO

vinfo(1), igrep(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
