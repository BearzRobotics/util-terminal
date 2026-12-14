# NAME

iview - browse a collection of images in the terminal

# SYNOPSIS

    iview [-r] [-0] [-t MS] [FILE | DIRECTORY]...

    iview -h | --help | --version

As part of the multicall binary: `util-terminal iview [OPTIONS] ...`. The standalone executable is `iview`, or with a build prefix such as `-Dprogram-prefix=t`, `tiview`.

# DESCRIPTION

**iview** shows a list of images on the left. For the selected one it shows the format, size, file size, colour model, alpha, animation frames, colour profile, and, for photos, the camera and the date taken, and under them a preview (Kitty, iTerm2 or Sixel graphics, else made of characters, as also inside tmux and screen). Enter shows the image as large as the terminal allows; there, space (or **n**, or the right arrow) goes to the next image and backspace (or **p**, or the left arrow) to the previous. Photos taken with the camera turned are shown upright.

The images come from the operands (files, or directories whose image files, and links to image files, are listed; **-r** descends into subdirectories, but not into linked ones), or, with no operand, from standard input when it is not a terminal (one name per line, or NUL separated with **-0**; for example `igrep --min-width=2000 -r ~/Pictures | iview`), or from the current directory.

An image is read and decoded only when you stop on it for a moment (150 ms), in the child process the decoder always uses, and kept, shrunk to at most 1600 pixels on a side, for about a dozen images; going back to one of them is instant. Only as many pixels as the picture covers on screen are sent to the terminal.

Keys: **j**/**k** or the arrow keys move; **PgUp**/**PgDn** page; **g**/**G** or **Home**/**End** go to the first and last; **/** starts a filter (every word you type must be in the name, any case; **Enter** keeps it, **Esc** clears it); **Enter** shows the image large; **q** or **Esc** quits (in the large view, goes back; with a filter, Esc clears that first).

**y** copies the full path of the file to the clipboard (the terminal must allow it, with OSC 52). **P** quits and prints the path on standard output, so `cp "$(iview)" /elsewhere` works. **F2** renames the file, never over another, and **F8** or Delete moves it to the trash after asking.

# OPTIONS

-r, --recursive
: Descend into directories.

-0, --null
: Names on standard input end with NUL instead of newline.

-t MS, --timeout=MS
: Longest silence to wait for the terminal (1-60000, default 500).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Everything is drawn on the terminal's alternate screen, which is restored on exit, also when the program is ended by SIGTERM, SIGHUP or SIGQUIT (so for every full-screen command here). Nothing is written to standard output. Names and metadata shown are cut to fit and have control characters replaced by `?`.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Quit normally. |
| 1 | Nothing to browse. |
| 2 | Invalid usage. |
| 4 | The terminal could not be opened or read, or standard input could not be read. |

# EXAMPLES

    iview ~/Pictures

    iview -r ~/Pictures/holiday

    igrep -r --min-width=3000 ~/Pictures | iview

# SECURITY CONSIDERATIONS

Image files are untrusted. Their pixels are decoded only in a forked child process, after an allowlist of formats and a check of the pixel count the header claims (at most 100 megapixels); files over 64 MiB are not read. Names and metadata are cleaned of control characters before they are drawn, so a hostile file cannot send commands to the terminal.

# RESOURCE USAGE

The file being looked at (at most 64 MiB) and its decoded pixels while decoding; afterwards at most about 10 MiB for each of about a dozen kept pictures.

# COMPATIBILITY

Linux. Command syntax and output are experimental.

# LIMITATIONS

- Animated images show their first frame.
- The list is read once; files added later are not noticed.
- Names are cut by bytes, not by display width, so wide characters can make a row too long.
- Only files with a known image extension are listed from directories; name other files on the command line to include them.

# SEE ALSO

icat(1), iinfo(1), igrep(1), ithumb(1), iresize(1), vview(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
