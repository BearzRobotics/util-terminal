# NAME

aplay - play audio files

# SYNOPSIS

    aplay [OPTION]... FILE...

    aplay -h | --help | --version

As part of the multicall binary: `util-terminal aplay [OPTIONS] ...`. The standalone executable is `aplay`, or with a build prefix such as `-Dprogram-prefix=t`, `taplay`.

# DESCRIPTION

**aplay** plays the files one after another through the default audio output. WAV, FLAC and MP3 files are decoded by vendored C decoders (dr_wav, dr_flac, minimp3) running in a **child process**, so a damaged file can crash only that child. Every other format that FFmpeg reads (Ogg, Opus, M4A, AAC, WMA and the audio of video files) is decoded by **ffmpeg** run as a child process, converted to 48 kHz stereo; ffmpeg is optional and only needed for those files. Sound is played by miniaudio, which uses PulseAudio or PipeWire, ALSA or JACK, whichever is available.

The program shows what it plays on standard error and ends when the last file has played. Press Ctrl-C to stop.

# OPTIONS

-b NAME, --backend=NAME
: `auto` (default) uses the native decoders for WAV, FLAC and MP3 and ffmpeg for the rest, and also falls back to ffmpeg for a WAV, FLAC or MP3 file the native decoder cannot read; `native` never runs ffmpeg; `ffmpeg` always uses it.

-q, --quiet
: Do not print the name, sample rate and length of each file.

--null
: Play to miniaudio's null device: nothing is heard, but playback takes the real time of the file. For tests.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Diagnostics and the per-file line go to standard error; nothing is written to standard output.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every file was played. |
| 1 | A file was missing, not decodable, or its decoder stopped early (the rest are still played). |
| 2 | Invalid usage. |
| 3 | No audio output device could be opened, or ffmpeg was needed and is not installed. |

# EXAMPLES

    aplay song.flac

    aplay --backend=native ~/Music/*.mp3

    aplay lecture.m4a

# SECURITY CONSIDERATIONS

Files are untrusted. Neither decoder runs in the main process: the native one is a forked child with a CPU limit and a 2 GiB memory limit that hands back only PCM through a pipe, and ffmpeg is started with only the `file` protocol allowed and with the name given as `file:NAME`, so names that begin with `-` are safe. The main process never interprets the file.

# RESOURCE USAGE

One decoder child per file at a time; a few hundred KiB of buffers; the output device's own buffer.

# COMPATIBILITY

Linux (tested with PipeWire). Command syntax and output are experimental.

# LIMITATIONS

- No seeking, pausing, volume control or playlists; start it again to play something else.
- Each file opens the audio device again, so there can be a short gap between files.
- Files decoded by ffmpeg are always converted to 48 kHz stereo.
- Sample rates and channel layouts are passed to the device as they are in the file; the device library converts them if it must.
- Playing sound has not been tested on every system; `--null` shows that decoding works when there is no sound device.

# SEE ALSO

ainfo(1), agrep(1), vinfo(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
