# NAME

util-terminal - terminal-aware utilities in one multicall executable

# SYNOPSIS

    util-terminal COMMAND [ARGUMENTS]

    util-terminal --list | --help

    COMMAND [ARGUMENTS]    (through a link named after a command's executable, e.g. detect)

# DESCRIPTION

`util-terminal` bundles the project's terminal utilities. Each command is also available as a standalone executable. Both forms run the same library code.

# COMMANDS

Each is documented in its own page, NAME(1). The standalone executable of NAME is NAME, with the prefix given by `-Dprogram-prefix` if the build used one.

## Images

icat
: Show images in the terminal.

iinfo
: Display image metadata.

igrep
: List the images that match criteria.

iview
: Browse images.

ithumb
: Make thumbnails.

iresize
: Resize images.

iconvert
: Convert images to another format.

## Files

fm
: Manage files in two panels.

## Audio

aplay
: Play sound files.

ainfo
: Display audio metadata.

agrep
: List the audio files that match criteria.

athumb
: Show or extract cover pictures.

awave
: Draw waveforms.

aview
: Browse and play audio.

aconvert
: Convert audio files.

## Video

vinfo
: Display video metadata.

vplay
: Play videos.

vview
: Browse videos.

vthumb
: Extract frames.

vgrep
: List the videos that match criteria.

vconvert
: Convert videos.

## PDF documents

pinfo
: Display document metadata.

pgrep
: Search the text of documents.

pview
: Read documents.

pcat
: Print pages as text or pictures.

pconvert
: Convert documents and images.

## Terminal

clipboard
: Copy and paste through the terminal.

detect
: Report terminal capabilities.

test
: Exercise terminal features.

fonts
: List, describe and preview fonts.

themes
: Browse and try colour themes.

hints
: Pick URLs and paths from output.

unicode
: Search and inspect characters.

# JSON RECORDS

Text is the default everywhere. These rules are shared with util-core and util-unix, so that a shell can pipe records between them.

**--json** writes one array; **--json=lines** one object a line. Every record about a file has `path`, which is `null` for standard input. A name that is not UTF-8 has U+FFFD in `path` and also `path_bytes`, all its bytes in hexadecimal. A summary record has `"total": true`.

**--json-in** reads such records (an array, or one a line) and works on the files they name, taking `path_bytes` if present, else `path`. Summaries are passed over. Input that is not JSON, or a record without a path, is a usage error, and every record is checked before any file is touched. Commands that write files refuse a name that has lost bytes. File operands cannot be given as well. With no records nothing is done: the current folder is never used instead.

**--from-json** (igrep, agrep, vgrep, aview, vview) is different: it takes the information in the records and does not read the files again.

For each program, `share/structured/NAME.json` says how to ask for records and which columns to show.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success. |
| 2 | Missing command or invalid usage. |
| 127 | Unknown command. |

Commands that cannot run because the terminal lacks a required protocol print which protocol is missing and why (unsupported, or no answer to the probe) on standard error and exit with status 5. A terminal that explicitly lacks the protocol is never overridden; when the terminal merely gave no answer, an explicit option such as `--protocol` may force the attempt.

| Status | Meaning |
|---|---|
| 5 | A required terminal protocol is unavailable. |

Commands define any further statuses.

# SEE ALSO

detect(1), icat(1), pview(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
