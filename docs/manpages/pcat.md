# NAME

pcat - print the pages of PDF documents to the terminal

# SYNOPSIS

    pcat [OPTION]... FILE...

    pcat -h | --help | --version

As part of the multicall binary: `util-terminal pcat [OPTIONS] ...`. The standalone executable is `pcat`, or with a build prefix such as `-Dprogram-prefix=t`, `tpcat`.

# DESCRIPTION

**pcat** prints the pages of each FILE in order and exits. FILE `-` is standard input.

On a terminal with Kitty, iTerm2 or Sixel graphics, pages are drawn as pictures, each fitting on the screen unless **--fit-width** or **--width** is given. Anywhere else, including a pipe or a file, their text is printed in reading order. In text, pages are separated by a blank line on a terminal; otherwise each page ends with a form feed.

Each file is parsed, and each page drawn, in a child process (decision 0009).

EPUB books are printed too, always as text, with chapters in place of pages (also for **-p**).

# OPTIONS

-p, --pages=RANGE
: Only these pages, counted from 1: `N`, `N-M`, `N-` or `-M`.

-t, --text
: Print text even where pictures could be shown.

-f, --fit-width
: Make each page as wide as the terminal.

-w, --width=COLS
: Make each page COLS columns wide.

--protocol=NAME
: `auto` (default), `kitty`, `iterm2`, `sixel` or `ansi` (pictures made of characters, which `auto` does not use: the text reads better). Naming one also writes pictures into a pipe or file. A named protocol is never replaced by text.

--medium=NAME
: How picture data is sent: `auto` (default), `inline`, `zlib` or `shm` (see icat(1)). Unlike icat, `auto` compresses whenever shared memory is not available.

--timeout=MS
: Terminal detection timeout, 1 to 60000 (default 500).

--password=PW
: Password of encrypted files. Other users can see it in the process list.

--password-file=F
: Read the password from the first line of F.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success. |
| 1 | A file or page could not be shown, or there is no such page. |
| 2 | Invalid usage. |
| 4 | Terminal or output I/O error. |
| 5 | The protocol or medium asked for is unavailable. |

# EXAMPLES

    pcat -p1 manual.pdf
    pcat --text -p3-5 manual.pdf | less

# SECURITY CONSIDERATIONS

As for pinfo(1). Control characters in a document's text are printed as `?`, so a file cannot send sequences to the terminal.

# LIMITATIONS

- Text is in reading order; the layout of the page (columns, tables) is not reproduced.
- Pictures of text with no embedded font need the Liberation fonts.
- Pictures are drawn for the terminal's size when printed and are not redrawn if it changes.

# SEE ALSO

pview(1), pinfo(1), pgrep(1), icat(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
