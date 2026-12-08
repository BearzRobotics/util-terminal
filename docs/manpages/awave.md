# NAME

awave - draw the waveform of an audio file

# SYNOPSIS

    awave [-c COLUMNS] [-r ROWS] [-T] [-n] FILE

    awave -j [-c COLUMNS] FILE

    awave --help | --version

As part of the multicall binary: `util-terminal awave [OPTIONS] ...`. The standalone executable is `awave`, or with a build prefix such as `-Dprogram-prefix=t`, `tawave`.

# DESCRIPTION

**awave** decodes the whole file and draws, for each column, the lowest and highest level in that stretch of the sound, with the channels mixed into one. On a terminal with Kitty graphics the waveform is a picture, each column as wide as a terminal cell and **--rows** rows tall; otherwise it is made of block characters (two pixel rows to a character). Under it a line gives the start and the length of the file.

The file is decoded as `aplay` decodes it: WAV, FLAC and MP3 by the built-in decoders in a child process, anything else (Ogg, Opus, AAC and others) by ffmpeg if installed. The decoding takes as long as the file's decoded length needs, not its playing time.

Quiet recordings look flat; **--normalize** scales the loudest part to the full height. Silence is drawn as a line through the middle.

# OPTIONS

-c N, --columns=N
: Width in columns. Default: the terminal's width, or 80 when standard output is not a terminal, or 100 with `--json`.

-r N, --rows=N
: Height in rows (default 8).

-T, --text
: Use block characters even on a terminal that can show the picture.

-n, --normalize
: Scale so the loudest part reaches the full height.

-j, --json
: Write the peaks as one JSON object instead of drawing: `duration` (seconds), `sample_rate`, `channels` and `peaks`, a list of `[lowest, highest]` pairs in the range -32768 to 32767, one for each column. Field names are experimental.

-t MS, --timeout=MS
: Longest silence to wait for the terminal while finding out whether it can show pictures (1-60000, default 500).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

--help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

The waveform, then a line with `0:00` at the left and the length at the right. Redirected output is text, never a picture.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success. |
| 1 | The file cannot be read or decoded, or has no sound. |
| 2 | Invalid usage. |
| 3 | ffmpeg is needed for this format and is not installed. |
| 4 | Output failed. |

# EXAMPLES

    awave song.flac

    awave --text --columns=60 --rows=4 song.mp3 > wave.txt

    awave --json --columns=200 song.wav

# SECURITY CONSIDERATIONS

Audio files are untrusted. They are decoded only in a child process (the built-in decoders in a forked child with limits on time and memory, or ffmpeg started with only the `file` protocol allowed); this program reads only PCM samples from a pipe. Memory use is one 4-byte entry per 1024 frames of sound.

# RESOURCE USAGE

CPU time for decoding the entire file; memory about 4 bytes per 1024 frames (about 8 KiB for a minute of 48 kHz sound) plus the picture.

# COMPATIBILITY

Linux. The picture needs a Kitty graphics terminal and not tmux or GNU screen; otherwise text is written. Command syntax and output are experimental. There is no spectrogram yet.

# SEE ALSO

ainfo(1), aplay(1), athumb(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
