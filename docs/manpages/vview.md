# NAME

vview - browse a collection of videos in the terminal

# SYNOPSIS

    vview [-r] [-0] [-w PX] [-t MS] [FILE | DIRECTORY]...

    vview [-w PX] [-t MS] --from-json < vgrep.json

    vview -h | --help | --version

As part of the multicall binary: `util-terminal vview [OPTIONS] ...`. The standalone executable is `vview`, or with a build prefix such as `-Dprogram-prefix=t`, `tvview`.

# DESCRIPTION

**vview** shows a list of videos on the left. For the selected one it shows the length, size, container, video and audio streams and title on the right, and under them a strip of six frames taken evenly through the video (Kitty, iTerm2 or Sixel graphics, else made of characters, as also inside tmux and screen). Enter plays the video with the same player as vplay(1).

The videos come from the operands (files, or directories whose video files are listed; **-r** descends into subdirectories), or, with no operand, from standard input when it is not a terminal (one name per line, or NUL separated with **-0**), or from the current directory. Piping works as with any list: `vgrep --min-duration=600 -r ~/Videos | vview`. With **--from-json**, standard input is the JSON that vinfo(1) or vgrep(1) wrote with **--json**; the details are then taken from it and nothing is probed until you press Enter.

Details and frames are made only for the video you stop on, a moment after you stop (200 ms), so moving quickly through the list costs nothing. They are made by **ffprobe** and **ffmpeg** in child processes and kept for about forty videos; going back is instant.

Keys: **j**/**k** or the arrow keys move; **PgUp**/**PgDn** page; **g**/**G** or **Home**/**End** go to the first and last; **/** starts a filter (the words you type must all be in the name, any case; **Enter** keeps the filter, **Esc** clears it); **Enter** or **p** plays; **q** or **Esc** quits (with a filter, Esc clears that first). While a video plays: **q** or **Esc** stops it and returns to the list, **space** pauses.

**y** copies the full path of the file to the clipboard (the terminal must allow it, with OSC 52). **P** quits and prints the path on standard output, so `cp "$(vview)" /elsewhere` works. **F2** renames the file, never over another, and **F8** or Delete moves it to the trash after asking.

# OPTIONS

-r, --recursive
: Descend into directories.

-0, --null
: Names on standard input end with NUL instead of newline.

--from-json
: Read the JSON array written by `vinfo --json` or `vgrep --json` from standard input.

-w PX, --width=PX
: The widest frame sent when playing, in pixels (16-7680, default 960). See vplay(1).

-t MS, --timeout=MS
: Longest silence to wait for the terminal (1-60000, default 500).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Everything is drawn on the terminal's alternate screen, which is restored on exit. Nothing is written to standard output. Names shown are cut at the start when too long, and control characters in them are shown as `?`.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Quit normally. |
| 1 | Nothing to browse. |
| 2 | Invalid usage, or the JSON could not be read. |
| 3 | ffmpeg or ffprobe is not installed (shown while browsing). |
| 4 | The terminal could not be opened or read, or standard input could not be read. |

# EXAMPLES

    vview ~/Videos

    vview -r ~/Videos/holiday

    vgrep -r --min-duration=600 --codec=h264 ~/Videos | vview

    vgrep -r --json ~/Videos | vview --from-json

# SECURITY CONSIDERATIONS

File names and the text read from files are untrusted. File contents are parsed only by ffprobe and ffmpeg in child processes, started with only the `file` protocol allowed and the name passed as `file:NAME`. Names and tags are cleaned of control characters before they are drawn, so a hostile name cannot send commands to the terminal. The frame strip is a PNG made by ffmpeg whose size is checked before it is sent.

# RESOURCE USAGE

One probe and one PNG of a few hundred KiB for each of at most about forty videos kept at a time; one ffprobe or ffmpeg child at a time while browsing.

# COMPATIBILITY

Linux. Command syntax and output are experimental.

# LIMITATIONS

- No sound when playing (see vplay(1)).
- The list is read once; files added later are not noticed.
- Names are cut by bytes, not by display width, so wide characters can make a row too long.
- Only videos are listed from directories (by extension); name other files on the command line to include them.

# SEE ALSO

vplay(1), vinfo(1), vgrep(1), vthumb(1), icat(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
