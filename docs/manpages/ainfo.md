# NAME

ainfo - display audio file metadata

# SYNOPSIS

    ainfo [-a | --all] [OPTION]... FILE...

    ainfo -h | --help | --version

As part of the multicall binary: `util-terminal ainfo [OPTIONS] ...`. The standalone executable is `ainfo`, or with a build prefix such as `-Dprogram-prefix=t`, `tainfo`.

# DESCRIPTION

**ainfo** reads the container and tag data of audio files in pure Zig, without any other program: WAV (including LIST INFO tags), FLAC (STREAMINFO, Vorbis comments, pictures), MP3 (ID3v2.2 to 2.4 and the first frame, including a Xing or Info header) and Ogg Vorbis and Opus. Only the first 256 KiB of a file (and, for Ogg, the last 64 KiB) are read and nothing is decoded. Other formats (M4A, AAC, WMA) are not recognised; use vinfo(1), which asks ffprobe.

Text is the default output. **-j** writes JSON for programs and for shells that pipe JSON.

# ALL METADATA

With **-a**, **ainfo** also lists every tag of the file, one `[group] key: value` line each, custom ones included. Groups: `id3` (every ID3v2 frame: text frames by frame ID, TXXX and WXXX by their description, COMM and USLT as `ID3:description`, PRIV and UFID as `ID3:owner` with their size; pictures by size only), `id3v1`, `vorbis` (every comment of FLAC, Ogg Vorbis and Opus, with the `vendor` string), `wav` (every INFO item; other chunks by size) and `flac` (picture and cue sheet blocks by size). Values are cleaned for the terminal (control characters, C1 controls, bidirectional overrides and bad UTF-8 are replaced; long values are cut at 2048 bytes) and a file lists at most 1024 entries. In JSON the entries are a `metadata` array of `{"group","key","value"}`.

agrep(1) searches the same entries with **--meta** and **--meta-text**.

# OPTIONS

-a, --all
: List all the metadata, as described above.

-j, --json[=lines]
: Write one JSON array with an object per file: `file`, `format`, `codec`, `lossless`, `sample_rate`, `channels`, `bits`, `duration` (seconds), `duration_estimated`, `bit_rate`, `cover`, `tags` (`title`, `artist`, `album`, `album_artist`, `date`, `track`, `genre`, `comment`) and `file_size`. Unknown values are `null`. Field names are experimental. With `=lines`, one object a line and no array (`=array` is the default).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

One block of `name: value` lines per file, separated by an empty line. Values the file does not state are left out. A duration marked "(estimated)" was worked out from the bit rate of the first MP3 frame and is only right for constant bit rate files. Control characters in tag text are replaced.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every file was read. |
| 1 | A file could not be read or is not recognised audio (the rest are still shown). |
| 2 | Invalid usage. |
| 4 | Writing the output failed. |

# EXAMPLES

    ainfo song.flac

    ainfo -j *.mp3 > library.json

# SECURITY CONSIDERATIONS

Files are untrusted. Every length is checked against the bytes read, counts are capped, and no decoder or other program runs. Tag text is shown with control bytes replaced, and escaped in JSON.

# RESOURCE USAGE

At most 320 KiB of file data per file, plus the tag strings.

# COMPATIBILITY

Linux (tested). Command syntax and output are experimental.

# LIMITATIONS

- ID3v1 and APE tags at the end of an MP3 are not read; an ID3v2 tag larger than 256 KiB is cut off.
- The duration of a variable bit rate MP3 without a Xing or Info header is an estimate.
- An Ogg stream with several logical streams (chained) reports the first and the last granule position found.
- WAV tags that follow the audio data are not found when the audio is larger than 256 KiB.

# SEE ALSO

vinfo(1), iinfo(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
