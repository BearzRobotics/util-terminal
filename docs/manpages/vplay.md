# NAME

vplay - play a video in the terminal

# SYNOPSIS

    vplay [OPTION]... FILE

    vplay -h | --help | --version

As part of the multicall binary: `util-terminal vplay [OPTIONS] ...`. The standalone executable is `vplay`, or with a build prefix such as `-Dprogram-prefix=t`, `tvplay`.

# DESCRIPTION

**vplay** shows a video in the terminal. In a terminal without the Kitty graphics protocol, and inside tmux or screen, each frame is made of characters, two pixels to a cell; what follows about sending and waiting applies to the Kitty protocol. ffprobe reads the size and frame rate, and **ffmpeg** (a child process, so the file is never parsed by this program) decodes, scales and converts the frames to raw RGBA on a pipe. Each frame is sent to the terminal as raw pixels under one image id, replacing the one before, and is followed by a question the terminal answers in order; the answer says the frame has been taken, so the player never runs ahead of the terminal. A frame that is a whole frame late when its turn comes is dropped, so the picture keeps its time. The video is shown on the alternate screen, which is restored when it ends.

Raw pixels are used because they need no decoding in the terminal; PNG frames would make some terminals decode each frame in a separate process. The default frame width of 960 pixels is a compromise; **test bench** shows what your terminal can take, and **--width** changes it.

There is **no sound** yet. The picture is shown at the size that fits the terminal, keeping the aspect ratio; the terminal scales the frames up to it.

# OPTIONS

-p, --protocol=NAME
: `auto` (default), `kitty` or `ansi` (characters).

-w PX, --width=PX
: The widest frame sent, in pixels (16-7680, default 960). A larger frame is sharper and slower to send.

-r N, --fps=N
: Frames per second to show (1-60). Default: the video's own rate, but at most 30.

-s T, --start=T
: Start T seconds into the video; seconds or `[[H:]M:]S`.

-l, --loop
: Play again when the video ends, until stopped.

--medium=HOW
: How frames reach the terminal: `auto` (default), `inline`, `zlib` or `shm`, as for icat(1). `auto` uses shared memory if the terminal reads it, zlib over SSH if the terminal takes it, and inline otherwise. Shared memory is by far the fastest. An explicit choice that cannot be used ends with status 5.

-q, --quiet
: Do not print the summary (frames shown and dropped) on standard error at the end.

-t MS, --timeout=MS
: Longest silence to wait for the terminal (1-60000, default 500).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

The picture goes to the terminal. At the end one line on standard error gives the frames shown and dropped and the size and rate used, and how the frames were sent.

Keys: **q**, **Esc** or **Ctrl-C** quit; **space** pauses and resumes.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | The video played to the end, or was stopped with a key. |
| 1 | The file could not be read or has no video, or ffmpeg produced no frames. |
| 2 | Invalid usage. |
| 3 | ffmpeg or ffprobe is not installed. |
| 4 | The terminal could not be opened or read. |
| 5 | The terminal lacks the protocol asked for, or refused a frame. |

# EXAMPLES

    vplay clip.mp4

    vplay --width=960 --fps=24 --start=1:30 film.mkv

    vplay --loop animation.webm

# SECURITY CONSIDERATIONS

Video files are untrusted. They are parsed and decoded only by ffprobe and ffmpeg in child processes; ffmpeg is started with only the `file` protocol allowed and the name passed as `file:NAME`, so a name beginning with `-` is not taken for an option. This program reads only the raw frames the pipe delivers, each of a size it chose. The terminal's replies are read to find a refusal; their text is shown only after control characters in it are cut off by the length limit and printed as given by the terminal, so a hostile terminal could print text, which is the terminal's own privilege.

# RESOURCE USAGE

One frame buffer (width x height x 4 bytes, 900 KiB at the default size) plus its base64, compressed or shared memory copy, and the two child processes. CPU use is dominated by ffmpeg's decoding and scaling and by the terminal's own drawing.

# COMPATIBILITY

Linux. Kitty graphics frames need a terminal that takes raw RGBA (Kitty, Ghostty, WezTerm, Konsole). Character frames are not paced by the terminal, so over a slow connection they fall behind. Command syntax and output are experimental.

# LIMITATIONS

- No sound, no seeking while playing, no playlists.
- Not through a multiplexer, because the question that paces the frames is only answered in order outside one.
- Speed depends on the terminal: a large frame may take longer to send than a frame lasts, and frames are then dropped. Run `test bench` to see what the terminal takes.
- Subtitles are not shown.

# SEE ALSO

vinfo(1), vthumb(1), icat(1), test(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
