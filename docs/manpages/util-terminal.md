# NAME

util-terminal - terminal-aware utilities in one multicall executable

# SYNOPSIS

    util-terminal COMMAND [ARGUMENTS]

    util-terminal --list | --help

    COMMAND [ARGUMENTS]    (through a link named after a command's executable, e.g. tdetect)

# DESCRIPTION

`util-terminal` bundles the project's terminal utilities. Each command is also available as a standalone executable. Both forms run the same library code.

# COMMANDS

iinfo
: Display image metadata. See iinfo(1).

igrep
: List the images that match criteria. See igrep(1).

detect
: Report terminal capabilities (standalone: `tdetect`). See detect(1).

test
: Exercise terminal features and report what works (standalone: `ttest`). See test(1).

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

detect(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
