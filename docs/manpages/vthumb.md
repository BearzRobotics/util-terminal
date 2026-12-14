# NAME

vthumb - make a still frame or a frame grid from a video

# SYNOPSIS

    vthumb [-s TIME] [-w PX] [-o FILE] FILE

    vthumb [--tiles=CxR] [-w PX] [-o FILE] FILE

    vthumb -h | --help | --version

As part of the multicall binary: `util-terminal vthumb [OPTIONS] FILE`. The standalone executable is `vthumb`, or with a build prefix such as `-Dprogram-prefix=t`, `tvthumb`.

# DESCRIPTION

**vthumb** writes one PNG picture made from a video: a single frame at a chosen position, or a grid of frames evenly spaced over the whole video (a storyboard). The PNG goes to standard output or a file, so it combines with other tools: `vthumb movie.mkv | icat -` shows it in the terminal.

Frames come from **ffmpeg**, and the length of the video from **ffprobe** (both part of FFmpeg, decision 0007 in the project's documentation); they must be installed. Seeking is used for every frame, so the time taken does not grow with the length of the video.

# OPTIONS

-s TIME, --time=TIME
: Position of the frame: seconds (`90`, `1.5`) or `[[H:]M:]S` (`1:30`, `0:01:30.5`). Default: 10% of the length of the video. Cannot be used with `--tiles`.

-w PX, --width=PX
: Width of a frame in pixels, 16 to 4096 (default 480). The height keeps the aspect ratio.

--tiles=CxR
: Make a grid of C columns and R rows (at most 64 frames) of frames evenly spaced over the video, at the middle of each equal part.

-o FILE, --output=FILE
: Write FILE instead of standard output. An existing file is kept unless `--force` is given.

-f, --force
: Let `--output` replace a file that exists. The video itself is never replaced.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Display help or version information and exit.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | The picture was written. |
| 1 | No frame could be made (not a video, or the position is past the end). |
| 2 | Invalid command-line usage. |
| 3 | ffmpeg or ffprobe is not installed. |
| 4 | Output error, or standard output is a terminal. |

# EXAMPLES

    vthumb movie.mkv | icat -
    vthumb --tiles=4x3 -w 240 -o storyboard.png movie.mkv
    vthumb -s 1:30:00 -o frame.png movie.mkv

# SECURITY CONSIDERATIONS

ffmpeg decodes the file in a separate process, with the file name given as a `file:` URL and only the file protocol allowed, so a name like `http://host/x` or `concat:a|b` is read as a file name. Only the PNG it writes comes back, limited to 64 MiB and 120 seconds, and its first bytes are checked. A refusal to write an image to a terminal keeps the picture's bytes from reaching it.

# RESOURCE USAGE

One ffmpeg process (plus one ffprobe unless `--time` is given). A grid opens the file once per frame.

# COMPATIBILITY

Linux (tested with FFmpeg 8.0). Command syntax and output are experimental.

# LIMITATIONS

- A grid has no labels or time stamps; there is no text rendering.
- Frames are taken at exact positions, not at key frames or scene changes.
- Rotation and aspect-ratio side data are applied as ffmpeg applies them.

# SEE ALSO

vinfo(1), icat(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
