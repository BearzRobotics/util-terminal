# NAME

pview - read PDF documents in the terminal

# SYNOPSIS

    pview [OPTION]... [FILE]

    pview --help | --version

As part of the multicall binary: `util-terminal pview [OPTIONS] ...`. The standalone executable is named `tpview`.

# DESCRIPTION

**pview** is a full-screen PDF reader in the manner of MS-DOS Edit: a menu bar (File, View, Search, Go, Help), drop-down menus, dialogs and a status line, worked by keyboard or mouse. It does not change documents.

The document is parsed once, in a child process (decision 0009). Search ignores the case of ASCII letters and wraps round at the end.

# OPTIONS

--password-file=F
: Read the password from the first line of F. Without it, pview asks.

--help, --version
: Print help or version to standard output and exit 0.

# KEYS

| Key | Action |
|---|---|
| F10, Alt and a menu's first letter | open a menu |
| Up, Down, k, j | scroll by a line |
| PgUp, PgDn, space | scroll by a screen, on to the next page |
| Left, Right | scroll sideways |
| [ ] | previous, next page |
| Home, End | first, last page |
| Ctrl-G | go to a page |
| Ctrl-F, / | find |
| n or F3, N | next, previous match |
| b | bookmarks |
| Ctrl-O | open another file |
| F1 | list the keys |
| q, Ctrl-C | quit |

A click opens a menu, picks an item or a bookmark and presses a dialog's buttons; the wheel scrolls.

# ENVIRONMENT

NO_COLOR
: If set, use bold, underline and reverse video only.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Quit normally. |
| 1 | The file named could not be opened. |
| 2 | Invalid usage. |
| 4 | Terminal I/O error. |

# EXAMPLES

    pview manual.pdf

# SECURITY CONSIDERATIONS

As for pinfo(1). Control characters in the document are shown as `?`, so a file cannot send sequences to the terminal.

# LIMITATIONS

- Alt keys need a terminal that sends them as an escape prefix.
- Character widths come from a short table, so some scripts may not line up.
- No selecting or copying within pview; use Shift with the mouse, as in most terminals.

# SEE ALSO

pinfo(1), pgrep(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
