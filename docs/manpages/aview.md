# NAME

aview - browse and play audio files in the terminal

# SYNOPSIS

    aview [-r] [--no-cover] [FILE | DIRECTORY]...

    aview [-0] < names

    aview --from-json < files.json

    aview -h | --help | --version

As part of the multicall binary: `util-terminal aview [OPTIONS] ...`. The standalone executable is `aview`, or with a build prefix such as `-Dprogram-prefix=t`, `taview`.

# DESCRIPTION

**aview** shows a list of audio files on the left. For the selected file the right side shows its tags, stream data and cover picture. The bottom shows what is playing and how long it has been playing, and how many files are queued.

Tags and stream data come from the same pure Zig reader as `ainfo`. The cover is the one `athumb` finds. It is drawn with Kitty, iTerm2 or Sixel graphics, else made of characters, and it is decoded in the image decoder's child process. Sound is decoded as `aplay` decodes it: WAV, FLAC and MP3 by the built-in decoders in a child process, anything else by ffmpeg if installed. It plays through miniaudio.

Details and covers are read only for the file you stop on, after a short pause, and are kept for a while so going back is instant.

Names come from the operands (directories are searched for audio files, with **-r** also below them), or from standard input, one per line, when it is not a terminal and no operand is given. With no operand and a terminal for input, the current directory is used. **--from-json** reads what `ainfo --json` or `agrep --json` writes, so a selection made with `agrep` can be browsed without reading the files again.

**y** copies the full path of the file to the clipboard (the terminal must allow it, with OSC 52). **P** quits and prints the path on standard output, so `cp "$(aview)" /elsewhere` works. **F2** renames the file, never over another, and **F8** or Delete moves it to the trash after asking.

# KEYS

j, k, Up, Down
: Move the selection. PgUp and PgDn move a page, g and G go to the first and last.

/
: Filter the list by words in the name. Enter keeps the filter, Esc clears it.

Enter
: Play the selected file now, and queue the files below it in the list. Whatever was queued before is dropped.

a
: Add the selected file to the end of the queue. When nothing is playing it starts at once.

c
: Clear the queue.

Space, p
: Pause or resume.

n
: Play the next file in the queue (stops when the queue is empty).

s
: Stop playing.

q, Esc (with a filter, Esc clears that first)
: Quit. Playing stops.

# OPTIONS

-r, --recursive
: Descend into directories.

-0, --null
: Names on standard input end with NUL instead of newline.

--from-json
: Read the JSON array written by `ainfo` or `agrep --json` from standard input. Nothing is read from the files until you select them.

--no-cover
: Do not draw cover pictures.

--null-device
: Play to a silent device that keeps real time. For testing; no sound is made.

-t MS, --timeout=MS
: Longest silence to wait for the terminal while detecting how pictures can be drawn (1-60000, default 500).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Quit normally. |
| 1 | No audio files to browse. |
| 2 | Invalid usage. |
| 4 | Terminal I/O error. |
| 130 | Interrupted while detecting the terminal. |

# EXAMPLES

    aview ~/Music

    agrep --json --artist=Bach -r ~/Music | aview --from-json

    find . -name '*.opus' | aview

# SECURITY CONSIDERATIONS

Audio files and cover pictures are untrusted. Sound is decoded in a child process with limits on time and memory (the built-in decoders) or by ffmpeg started with only the `file` protocol allowed. Covers go through the image decoder's child process. Names and tags are shown with control characters replaced by `?`. A file is only read for covers up to 64 MiB.

# RESOURCE USAGE

The list holds one small record per file. Details and covers of at most 24 files are kept (a cover is at most 320 pixels on a side, up to about 400 KiB). A playing file takes one child process, one pipe, and about a second of decoded sound in the output buffer.

# COMPATIBILITY

Linux. Through tmux or GNU screen covers are made of characters. While a file is being fed to the output, a slow decoder (ffmpeg starting) can delay a key press for a moment. There is no seeking, volume control or repeat yet. Keys and layout are experimental.

# SEE ALSO

ainfo(1), agrep(1), aplay(1), athumb(1), awave(1), vview(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
