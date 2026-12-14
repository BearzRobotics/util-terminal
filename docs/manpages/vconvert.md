# NAME

vconvert - convert videos

# SYNOPSIS

    vconvert [OPTION]... FILE...

    vconvert -h | --help | --version

As part of the multicall binary: `util-terminal vconvert [OPTIONS] ...`. The standalone executable is `vconvert`, or with a build prefix such as `-Dprogram-prefix=t`, `tvconvert`.

# DESCRIPTION

**vconvert** converts videos to MP4, WebM, Matroska or GIF by running **ffmpeg**, with choices that suit each. ffmpeg (a child process) does all reading and writing of media; vconvert chooses its arguments, shows how far it has got, and names the result only when it is complete.

| Format | Video | Sound |
|---|---|---|
| mp4, mkv | H.264, quality 23 | AAC 160 kbit/s |
| webm | VP9, quality 32 | Opus 128 kbit/s |
| gif | at most 480 pixels wide, 10 frames a second, its own palette | none |

Without **--output**, the result is named after the input with the new extension, beside it or in **--output-dir**, and the name is printed. Odd widths and heights are made even, as the encoders require.

# OPTIONS

-t, --to=FORMAT
: `mp4`, `webm`, `mkv` or `gif`. Default: from the name given with **--output**, else `mp4`.

-o, --output=FILE
: Write to FILE. One input only.

-d, --output-dir=DIR
: Write into DIR.

-c, --copy
: Move the streams into the new container without encoding them again: fast and lossless, but only where the container takes those codecs. Matroska keeps every stream.

-w, --width=PIXELS
: Width of the picture (16-8192); the height keeps the shape.

-r, --fps=N
: Frames a second (1-240).

-q, --crf=N
: Constant quality for mp4, webm and mkv (0-63): lower is better and larger.

-s, --start=TIME, -l, --length=TIME
: Begin at TIME, and take this much: seconds or `[[H:]M:]S`.

-a, --no-audio
: Leave the sound out.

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

    vconvert -t webm talk.mkv

    vconvert -s 1:30 -l 10 -o clip.gif talk.mkv

    vconvert -c -t mp4 recording.mkv

# SECURITY CONSIDERATIONS

File names are passed to ffmpeg as `file:` names, and ffmpeg may open nothing but files, so a name cannot become an option and a playlist cannot make it fetch from the network. Existing files are not replaced without **--force**, and never the input. The result is written to a temporary file beside it, which is removed if the conversion fails or is interrupted. When standard output is a terminal, control characters (C0, DEL and C1) and bytes that are not UTF-8 in a printed name are shown as `?`; to a pipe or a file the name is written exactly. Names in messages on standard error are always cleaned the same way. Control characters (C0, DEL and C1) and bytes that are not UTF-8 in ffmpeg's messages are shown as `?`.

# LIMITATIONS

- Only the encoders in the installed ffmpeg are available.
- ffmpeg picks one video and one sound stream, except with **--copy** to mkv.
- Subtitles are kept only as ffmpeg's defaults allow.

# SEE ALSO

vinfo(1), vplay(1), pconvert(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
