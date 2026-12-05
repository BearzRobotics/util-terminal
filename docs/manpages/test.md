# NAME

test - exercise terminal features and report whether each one works

# SYNOPSIS

    test [-t MS | --timeout=MS] [graphics]

    test --help | --version

As part of the multicall binary: `util-terminal test [OPTIONS]`. The standalone executable is named `ttest`.

# DESCRIPTION

**test** makes the terminal attached to the controlling TTY (`/dev/tty`) do real work and reads its reply. This differs from detect(1), which only asks what the terminal claims to support: a terminal can advertise a protocol and still fail a feature of it.

Each check prints one line:

PASS
: The terminal accepted the command and said so (`OK`).

FAIL
: The terminal replied with an error. The error text follows.

NONE
: The terminal did not reply. Inside a multiplexer that discards the command this is expected; see LIMITATIONS.

Nothing visible is drawn, and whatever a check created is deleted again.

## Test groups

graphics
: Kitty graphics protocol features. This is the default and, so far, the only group. Checks: transmission of a PNG (`a=t`).

# OPTIONS

-t MS, --timeout=MS
: Longest silence to wait for a reply, in milliseconds (1-60000, default 500).

--help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

Standard output carries one line per check, written after the terminal has been restored. Text from the terminal's replies is untrusted; control characters are replaced with `?`.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every check passed. |
| 1 | A check failed or got no reply, or writing the report failed. |
| 2 | Invalid command-line usage. |
| 4 | `/dev/tty` could not be opened or read, or the platform is unsupported. |
| 130 | Interrupted with Ctrl-C. |

# EXAMPLES

    test graphics

# SECURITY CONSIDERATIONS

Replies are untrusted input (see OUTPUT). The TTY is put into raw mode with signals disabled and restored, discarding unread input, before the program exits, including on Ctrl-C.

# RESOURCE USAGE

Fixed buffers of a few KiB; one `/dev/tty` descriptor; no allocation.

# COMPATIBILITY

Linux (tested). Tested terminals are listed in `docs/protocols/graphics.md`. Command syntax and output are experimental.

# LIMITATIONS

- Only one check exists so far (transmission); placement, cropping, deletion and multiple images are planned.
- Outside a multiplexer a final DA1 query ends the wait as soon as the terminal has answered. Inside tmux the wrapped command may be answered later or never (needs `allow-passthrough on`), so the whole idle timeout is waited. Inside GNU screen the checks report NONE.

# SEE ALSO

detect(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
