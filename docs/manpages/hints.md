# NAME

hints - pick URLs, paths and other text out of terminal output

# SYNOPSIS

    hints [OPTION]... [FILE]

    hints -h | --help | --version

As part of the multicall binary: `util-terminal hints [OPTIONS] ...`. The standalone executable is `hints`, or with a build prefix such as `-Dprogram-prefix=t`, `thints`.

# DESCRIPTION

**hints** shows text full screen with a short label on each thing worth taking from it. Typing a label writes that thing to standard output. The text comes from FILE, else from standard input; with neither, inside tmux, from the current pane.

The screen and keys are the controlling terminal's, so standard input and output can be pipes. Escape sequences and control characters in the text are removed. The end of the text is shown first, and has the shortest reach: labels are given from the last thing backwards. Equal texts share a label.

What is looked for (**--type**):

`url`
: `scheme://...`, `www....`, `mailto:...`

`email`
: addresses

`ip`
: IPv4, with port or prefix length; IPv6 written in full or with `::`

`path`
: names beginning `/`, `./`, `../` or `~/`; relative names with two slashes, or one and an extension; `file:line` and `file:line:column`

`hash`
: 7 to 128 hexadecimal digits holding both digits and letters

`number`, `word`, `line`
: only when asked for

# OPTIONS

-T, --type=KINDS
: Comma-separated kinds (default `url,email,ip,path,hash`).

-e, --regex=PATTERN
: Find a POSIX extended regular expression instead.

-l, --list
: Write everything found, one per line, in the order of each one's last appearance, and ask nothing.

-m, --multiple
: Pick several; Enter finishes, and typing a picked label again unpicks it.

-c, --copy
: Also copy what is picked to the clipboard (OSC 52; see clipboard(1)).

-0, --null
: End each result with NUL.

-h, --help, --version
: Print help or version to standard output and exit 0.

# KEYS

| Key | Action |
|---|---|
| a label | pick it; in capitals, pick and copy |
| Backspace | take back a letter |
| Up, Down, PgUp, PgDn | scroll |
| Enter | finish, with **--multiple** |
| Esc, Ctrl-C | cancel |

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Something was written. |
| 1 | Nothing found, or nothing picked. |
| 2 | Invalid usage. |
| 4 | Input or terminal error. |

# EXAMPLES

Open a URL from a build log:

    hints -T url build.log | xargs -r xdg-open

In `~/.tmux.conf`, take something from the pane with prefix and `f`. The `tr` removes the end of the line, which would otherwise run what is pasted into a shell:

    bind f display-popup -E -w 100% -h 100% 'hints -0 | tr -d "\0" | tmux load-buffer -w -'

# SECURITY CONSIDERATIONS

The text is untrusted: escape sequences in it never reach the terminal, and hints runs nothing with what it finds. Check a URL or path before passing it to a program that acts on it.

# LIMITATIONS

- The colours of the input are not kept.
- The kinds are recognised by shape; a path without a slash or line number is not.
- A thing broken over two lines of the input is found as two.

# SEE ALSO

clipboard(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
