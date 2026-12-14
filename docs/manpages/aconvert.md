# NAME

aconvert - convert audio files

# SYNOPSIS

    aconvert [OPTION]... FILE...

    aconvert -h | --help | --version

As part of the multicall binary: `util-terminal aconvert [OPTIONS] ...`. The standalone executable is `aconvert`, or with a build prefix such as `-Dprogram-prefix=t`, `taconvert`.

# DESCRIPTION

**aconvert** converts audio files, or the first sound track of a video, by running **ffmpeg**.

| Format | Coding by default |
|---|---|
| mp3 | MP3, variable bit rate, about 190 kbit/s |
| m4a | AAC 192 kbit/s |
| ogg | Vorbis, quality 5 |
| opus | Opus 128 kbit/s |
| flac | FLAC |
| wav | PCM, 16 bit, or 24 bit when the input says it has more than 16 |

Tags are kept. A cover picture is kept in mp3, m4a and flac. Without **--output**, the result is named after the input with the new extension, beside it or in **--output-dir**, and the name is printed.

# OPTIONS

-t, --to=FORMAT
: `mp3`, `m4a`, `ogg`, `opus`, `flac` or `wav`. Default: from the name given with **--output**, else `mp3`.

-o, --output=FILE
: Write to FILE. One input only.

-d, --output-dir=DIR
: Write into DIR.

-b, --bitrate=KBIT
: Kilobits a second (8-512), for mp3, m4a, ogg and opus.

-r, --rate=HZ
: Samples a second (8000-384000). Opus takes only 8000, 12000, 16000, 24000 and 48000.

-C, --channels=N
: 1 for mono, 2 for stereo, up to 8.

-s, --start=TIME, -l, --length=TIME
: Begin at TIME, and take this much: seconds or `[[H:]M:]S`.

-f, --force
: Replace files that exist.

-Q, --quiet
: Show no progress. It is shown only when standard error is a terminal.

-n, --print-command
: Write the ffmpeg command that would be run, quoted for a shell, and do nothing.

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

    aconvert -t opus -b 96 album/*.flac

    aconvert -t mp3 talk.mp4

    aconvert -s 0:30 -l 15 -o ring.ogg song.mp3

# SECURITY CONSIDERATIONS

File names are passed to ffmpeg as `file:` names, and ffmpeg may open nothing but files, so a name cannot become an option and a playlist cannot make it fetch from the network. Existing files are not replaced without **--force**, and never the input. The result is written to a temporary file beside it, which is removed if the conversion fails or is interrupted. When standard output is a terminal, control characters (C0, DEL and C1) and bytes that are not UTF-8 in a printed name are shown as `?`; to a pipe or a file the name is written exactly. Names in messages on standard error are always cleaned the same way.

# LIMITATIONS

- Keeping a cover needs FFmpeg 7.1 or later.
- Covers are not carried into ogg, opus or wav, and a cover stored in an Ogg or Opus input is not carried over.
- WAV holds few tags.
- Only the encoders in the installed ffmpeg are available.

# SEE ALSO

ainfo(1), aplay(1), vconvert(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
