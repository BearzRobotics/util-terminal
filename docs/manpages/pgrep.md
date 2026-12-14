# NAME

pgrep - search the text of PDF files

# SYNOPSIS

    pgrep [OPTION]... PATTERN FILE|DIRECTORY...

    pgrep --help | --version

As part of the multicall binary: `util-terminal pgrep [OPTIONS] ...`. The standalone executable is `pgrep`, or with a build prefix such as `-Dprogram-prefix=t`, `tpgrep`.

# DESCRIPTION

**pgrep** takes the text of each page of a PDF in reading order and prints the lines that match PATTERN, each preceded by its page number (counted from 1). A line is a line as laid out on the page, so a phrase broken over two lines is not found, and pictures of text (scans) hold no text to find.

Each file is parsed in a child process (decision 0009).

EPUB books are searched too: the number printed is the chapter, a line is a paragraph, and the JSON label is the chapter title. **-r** includes `.epub` files.

# OPTIONS

-E, --extended-regexp
: PATTERN is a POSIX extended regular expression. The default is a basic one.

-F, --fixed-strings
: PATTERN is plain text.

-i, --ignore-case
: Ignore case. With **-F**, ASCII letters only.

-v, --invert-match
: Select the lines that do not match.

-c, --count
: Print the number of matching lines of each file.

-l, --files-with-matches
: Print the names of the files that have a match.

-q, --quiet
: Print nothing; stop at the first match.

-H, --with-filename; -h, --no-filename
: Start each line with the file name, or do not. The default is to do so when there are several operands or with **-r**.

-p RANGE, --pages=RANGE
: Search only pages `N`, `N-M`, `N-` or `-M`.

-r, --recursive
: Search the files named `.pdf` below each directory operand. Symbolic links are not followed.

--meta=KEY[=TEXT]
: Any metadata entry, custom ones included: some entry whose key is KEY and, if TEXT is given, whose value contains TEXT. Case is ignored; `*` in KEY stands for any characters; `group:KEY` also names the group (`info`, `xmp`, `epub`). `--meta==TEXT` accepts any key. The option can be repeated; every term must be met, each by some entry. A file that does not meet every term is not searched. **pinfo --all** shows what there is to search.

--meta-text=TEXT
: Some value contains TEXT, ignoring case.

-j, --json[=lines]
: Write a JSON array of matching lines. Not with -c, -l or -q. With `=lines`, one object a line and no array (`=array` is the default).

--password=PW, --password-file=F
: Password of encrypted files, as for pinfo(1).

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

--help, --version
: Print help or version to standard output and exit 0. There is no short form of `--help`: `-h` is `--no-filename`, as in grep.

# OUTPUT

`[FILE:]PAGE:TEXT`, one line per match. Control characters from the file are replaced with `?`.

JSON keys (experimental): `path`, `page`, `label` (the page's own number, such as `iv`), `line` (within the page), `text`, `start` and `end` (byte offsets of the first match in `text`).

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | A line matched. |
| 1 | No line matched. |
| 2 | Invalid usage, or a file or page could not be read (with -q, a match still gives 0). |
| 4 | Writing the output failed. |

# EXAMPLES

    pgrep -i 'annual report' report.pdf

    pgrep -rl -E 'invoice [0-9]+' ~/Documents

    pgrep -p 1-3 -F 'Abstract' paper.pdf

# SECURITY CONSIDERATIONS

As for pinfo(1): files are untrusted, parsing is isolated for crashes but not sandboxed. A very costly regular expression on a very long line counts as no match.

# RESOURCE USAGE

One file at a time, held in memory (at most 512 MiB). At most 64 MiB of output is taken from one file.

# COMPATIBILITY

Linux. Command syntax and output are experimental.

# LIMITATIONS

- No match across lines or pages.
- No `--from-json` yet.
- Results of one file appear when the whole file has been searched.

# SEE ALSO

pinfo(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
