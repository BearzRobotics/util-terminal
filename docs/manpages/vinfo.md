# NAME

vinfo - display video and audio file metadata

# SYNOPSIS

    vinfo [-a | --all] [-j | --json] FILE...

    vinfo -h | --help | --version

As part of the multicall binary: `util-terminal vinfo [OPTIONS] FILE...`. The standalone executable is `vinfo`, or with a build prefix such as `-Dprogram-prefix=t`, `tvinfo`.

# DESCRIPTION

**vinfo** prints what a media file states about itself: the container, duration, size and overall bit rate; every stream with its type, codec, profile, resolution, frame rate, pixel format, sample rate, channel layout, bit rate, language and title; the chapters; and the container's tags. Nothing is decoded or played.

The information comes from **ffprobe**, part of FFmpeg, which must be installed (decision 0007 in the project's documentation). vinfo runs it as a separate program and reads its JSON output; it does not parse media files itself. Audio files work as well as video files.

Text is the default. Values the file does not state are left out of the text output and are `null` in JSON.

# ALL METADATA

With **-a**, **vinfo** also lists every tag ffprobe reports, one `[group] key: value` line each, custom ones included. Groups: `format` (the container's tags), `stream0`, `stream1`, ... (the tags of each stream, by ffprobe's index) and `chapter0`, ... (each chapter's tags). Values are cleaned for the terminal (control characters, C1 controls, bidirectional overrides and bad UTF-8 are replaced; long values are cut at 2048 bytes) and a file lists at most 1024 entries. In JSON the entries are a `metadata` array of `{"group","key","value"}`.

vgrep(1) searches the same entries with **--meta** and **--meta-text**.

# OPTIONS

-a, --all
: List all the metadata, as described above.

-j, --json[=lines]
: Write a JSON array with one object per file: `file`, `format`, `format_long`, `duration` (seconds), `size`, `bit_rate`, `streams` (`index`, `type`, `codec`, `profile`, `width`, `height`, `fps`, `pix_fmt`, `sample_rate`, `channels`, `channel_layout`, `bit_rate`, `language`, `title`), `chapters` (`start`, `end`, `title`) and `tags` (an object). Field names are experimental. With `=lines`, one object a line and no array (`=array` is the default).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Display help or version information and exit.

# OUTPUT

One block per file, separated by an empty line. Control characters in names and tags are shown as `?`. Diagnostics go to standard error.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every file was read. |
| 1 | A file could not be read as media (the others are still printed). |
| 2 | Invalid command-line usage. |
| 3 | ffprobe is not installed. |
| 4 | Writing the output failed. |

# EXAMPLES

    vinfo movie.mkv
    vinfo --json *.mp4 | jq '.[] | select(.duration > 3600) | .file'

# SECURITY CONSIDERATIONS

Media files are complex and hostile ones are a known way to attack players, so all parsing is left to ffprobe in a separate process; vinfo only reads its JSON, with bounds on the size of the output (4 MiB) and the time taken (60 seconds), and treats every value as possibly missing or malformed.

The file name is given to ffprobe as a `file:` URL and only the file protocol is allowed, so a name such as `http://host/x`, `concat:a|b` or `pipe:` is read as a file name and never opens a network connection or another file. A name that begins with `-` is not mistaken for an option.

**Privacy:** media files may carry location, device and software tags. vinfo prints the tags that are there.

# RESOURCE USAGE

One ffprobe process per file, run one after the other. ffprobe usually reads only the start and the index of a file.

# COMPATIBILITY

Linux (tested with FFmpeg 8.0). Needs ffprobe on the search path. Command syntax and output are experimental.

# LIMITATIONS

- No ffprobe, no output: there is not yet a built-in reader for container headers.
- Stream-level tags other than language and title, side data (rotation, HDR), disposition flags and per-frame data are not shown.
- Subtitle and attachment contents are not extracted.

# SEE ALSO

iinfo(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
