# NAME

pinfo - show what PDF files say about themselves

# SYNOPSIS

    pinfo [-a | --all] [OPTION]... FILE...

    pinfo -h | --help | --version

As part of the multicall binary: `util-terminal pinfo [OPTIONS] ...`. The standalone executable is `pinfo`, or with a build prefix such as `-Dprogram-prefix=t`, `tpinfo`.

# DESCRIPTION

**pinfo** reads PDF files with pdf-zig and prints their version, number of pages, page size, document information (title, author, subject, keywords, creator, producer, dates), whether they are encrypted or tagged, and how many bookmarks, attachments, form fields and signatures they have. All of it is what the file claims. **Signatures are counted, not verified.** FILE `-` reads standard input.

Each file is parsed in a child process, so a file that crashes the parser is reported and the next one is read (decision 0009).

EPUB books are read too: title, authors, language, publisher, and the number of chapters.

# ALL METADATA

With **-a**, **pinfo** also lists every piece of metadata, one `[group] key: value` line each, custom ones included. Groups: `info` (every key of a PDF's Info dictionary, custom ones too, with strings decoded to UTF-8), `xmp` (XMP properties of the PDF's metadata stream) and `epub` (the title, creators, language, subjects, publisher, date, identifier, description and rights of an EPUB). Custom `meta` entries of an EPUB's package file are not exposed by the book library and so are not listed. Values are cleaned for the terminal (control characters, C1 controls, bidirectional overrides and bad UTF-8 are replaced; long values are cut at 2048 bytes) and a file lists at most 1024 entries. In JSON the entries are a `metadata` array of `{"group","key","value"}`.

pgrep(1) searches the same entries with **--meta** and **--meta-text**.

# OPTIONS

-a, --all
: List all the metadata, as described above.

-j, --json[=lines]
: Write a JSON array with one object per readable file. With `=lines`, one object a line and no array (`=array` is the default).

--password=PW
: Password of encrypted files. Other users can see it in the process list; prefer **--password-file**.

--password-file=F
: Read the password from the first line of F.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

A block of `key: value` lines per file, blocks separated by an empty line. Lines with nothing to say are left out. The page size is that of the first page as displayed, in points (1/72 inch). Dates are shown as `YYYY-MM-DD HH:MM:SS` with the offset the file gives, or as written if they are not in the PDF date form. Control characters from the file (C0, DEL and C1) and bytes that are not UTF-8 are replaced with `?`. The version is the header's, or the catalog's `/Version` when that is a later one that looks like a version (digits and dots, at most 8 bytes).

JSON keys (experimental): `path`, `version`, `pages`, `page_width`, `page_height`, `sizes_vary`, `title`, `author`, `subject`, `keywords`, `creator`, `producer`, `created`, `modified` (null when absent), `encrypted`, `damaged`, `tagged`, `bookmarks`, `attachments`, `form_fields`, `signatures`, `size`.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Every file was read. |
| 1 | A file could not be read. |
| 2 | Invalid usage. |
| 4 | Writing the output failed. |

# EXAMPLES

    pinfo report.pdf

    pinfo -j *.pdf

# SECURITY CONSIDERATIONS

PDF files are untrusted, and pdf-zig's security has not been independently reviewed. The child process contains crashes and is limited to 60 seconds of CPU time and 4 GiB of memory. It is not a sandbox: it has the same rights as the program that started it.

# RESOURCE USAGE

The whole file is held in memory (at most 512 MiB).

# COMPATIBILITY

Linux. Elsewhere files are parsed in the same process. Command syntax and output are experimental.

# LIMITATIONS

- Fonts are not listed yet.
- Predefined CJK character maps are not built in.

# SEE ALSO

pgrep(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
