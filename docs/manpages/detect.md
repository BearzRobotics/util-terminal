# NAME

detect - report which terminal capabilities are supported, verified, unsupported or unknown

# SYNOPSIS

    detect [-j | --json] [-t MS | --timeout=MS]

    detect -h | --help | --version

As part of the multicall binary: `util-terminal detect [OPTIONS]`. The standalone executable is `detect`, or with a build prefix such as `-Dprogram-prefix=t`, `tdetect`.

# DESCRIPTION

**detect** asks the terminal attached to the controlling TTY (`/dev/tty`) what it can do, using a single batch of control-sequence queries, and prints a structured result. It works when standard output is redirected, because the queries use `/dev/tty`, not standard output.

Every capability has one of four states:

verified
: An active probe made the terminal do the thing and it worked (for example, the Kitty graphics query decoded a test image).

supported
: The terminal advertised the capability (a DA1 attribute, a recognised DEC private mode, or a Kitty keyboard reply), but nothing exercised it.

unsupported
: The terminal said it is unavailable (a DECRQM reply of "not recognised", or no Sixel attribute in its DA1 reply), or, for the Kitty graphics and Kitty keyboard queries only, it answered the final DA1 query while ignoring that one (the method the Kitty documentation prescribes).

unknown
: Not tested, or the terminal never answered.

Environment variables such as `TERM` and `COLORTERM` are printed as hints. They never change a result.

# OPTIONS

-j, --json
: Write one JSON object instead of text. Field names are experimental (see COMPATIBILITY).

-t MS, --timeout=MS
: Longest silence to wait for replies, in milliseconds. The wait restarts whenever bytes arrive. Range 1-60000. Default 500. Raise it on slow SSH links.

-h, --help
: Print help to standard output and exit 0.

--version
: Print version information to standard output and exit 0.

`--` ends option processing. No operands are accepted.

# QUERIES SENT

XTVERSION (`CSI > q`), Kitty keyboard flags (`CSI ? u`), a Kitty graphics query with a 1x1 pixel (`APC G ... a=q ... ST`), a second query that carries a tiny PNG (`f=100`, id 32) to learn whether the terminal decodes PNG data itself (reported as `kitty png`; nothing is shown or stored), DECRQM for modes 2004, 1004, 1006, 2026 and 2027, and finally Primary Device Attributes (`CSI c`), whose reply marks the end of the batch.

# OUTPUT

Standard output carries the report. Bytes taken from the terminal's replies are untrusted: in text output control characters are replaced with `?`, and in JSON output strings are escaped.

A final **backends** section (JSON object `backends`, with booleans) says whether the optional programs the media commands use are on `PATH`: `ffmpeg`, `ffprobe` (vinfo, vgrep, vthumb) and `mpv`. Only `PATH` is searched; nothing is run.

Standard error carries diagnostics.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | The terminal answered; results printed. |
| 1 | The terminal did not answer within the timeout (results, all unknown, are still printed), or writing the report failed. |
| 2 | Invalid command-line usage. |
| 5 | Reserved for commands that need a protocol the terminal lacks (not used by `detect`; see util-terminal(1)). |
| 4 | `/dev/tty` could not be opened or read, or the platform is unsupported. |
| 130 | Interrupted with Ctrl-C while probing. |

# ENVIRONMENT

TERM, TERM_PROGRAM, COLORTERM
: Reported as hints only.

TMUX, STY
: Mark a terminal multiplexer. Replies then come from the multiplexer, which may differ from the outer terminal.

SSH_CONNECTION, SSH_TTY
: Reported as a hint that the session is remote.

# EXAMPLES

Show the report:

    detect

Machine-readable, tolerant of a slow link:

    detect --json --timeout=2000 | jq .graphics

Use in a script:

    if detect --json | grep -q '"kitty":"verified"'; then echo kitty; fi

# SECURITY CONSIDERATIONS

Replies from the terminal are treated as untrusted input; see OUTPUT. The program puts the TTY into raw mode with signals disabled while probing and restores the previous settings (discarding unread input) before exiting, including on Ctrl-C and on errors. A process killed with SIGKILL cannot restore the terminal; run `reset` or `stty sane`.

# RESOURCE USAGE

Fixed 4 KiB reply buffer; one `/dev/tty` descriptor; no allocation of its own. Waits at most the idle timeout after the last received byte.

# COMPATIBILITY

Platforms: Linux (tested). Other POSIX systems are untested. Windows reports exit status 4.

Terminals: the query sequences are implemented from published documentation. Tested terminals are listed in `docs/protocols/detection.md`; no terminal is claimed compatible beyond that list.

Stability: command syntax and the text output are experimental; JSON field names are experimental until a first release.

# LIMITATIONS

- Inside tmux only the Kitty graphics query is sent through to the terminal outside (needs `allow-passthrough on`; the result is `verified`, or `unknown` when tmux discards it). Every other answer then describes tmux, not the terminal. Inside GNU screen all answers describe screen.
- Silence after DA1 is reported as `unsupported` only for the Kitty graphics and Kitty keyboard queries. A terminal that ignores the DECRQM mode queries (Konsole does) gets `unknown` for those modes, even if it supports them.
- iTerm2 inline images have no query, so that entry is always `unknown`.
- Colors (truecolor, palette) are not probed yet.

# SEE ALSO

util-terminal(1), stty(1), infocmp(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
