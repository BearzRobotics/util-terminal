# NAME

util-terminal - terminal-aware utilities in one multicall executable

# SYNOPSIS

    util-terminal COMMAND [ARGUMENTS]

    util-terminal --list | --help

    COMMAND [ARGUMENTS]    (through a link named after a command's executable, e.g. tdetect)

# DESCRIPTION

`util-terminal` bundles the project's terminal utilities. Each command is also available as a standalone executable. Both forms run the same library code.

# COMMANDS

Each is documented in its own page, NAME(1). The standalone executable of NAME is `tNAME`.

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
