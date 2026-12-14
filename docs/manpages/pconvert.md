# NAME

pconvert - convert PDF documents to text or pictures, and images to PDF

# SYNOPSIS

    pconvert [OPTION]... FILE...

    pconvert -h | --help | --version

As part of the multicall binary: `util-terminal pconvert [OPTIONS] ...`. The standalone executable is `pconvert`, or with a build prefix such as `-Dprogram-prefix=t`, `tpconvert`.

# DESCRIPTION

**pconvert** converts each FILE; `-` is standard input. The format wanted is given with **--to**, or taken from the ending of the **--output** name (`.txt`, `.png`, `.pdf`), and is otherwise text. No file is replaced without **--force**.

**text**: the text of the PDF files, in reading order, on standard output or in the **--output** file. Each page ends with a form feed; on a terminal, pages are separated by a blank line instead.

**png**: one picture for each page, named `NAME-PAGE.png` beside `NAME.pdf` (`page-PAGE.png` for standard input), the page number padded to the width of the page count. The names are printed. **--output** names the file when a single page is converted.

**pdf**: a new document with one page for each image, in the order given, each page the size of its picture at **--dpi**. JPEG files are stored as they are; other formats are decoded and stored without loss, keeping transparency. EXIF orientation is applied. If any image cannot be used, nothing is written.

# OPTIONS

-t, --to=FORMAT
: `text`, `png` or `pdf`.

-o, --output=FILE
: Write to FILE; `-` is standard output (picture and PDF data are not written to a terminal). Required for `pdf`.

-d, --output-dir=DIR
: For `png`, write the pictures into DIR, which must exist.

-p, --pages=RANGE
: For `text` and `png`, only these pages, counted from 1: `N`, `N-M`, `N-` or `-M`.

-r, --dpi=N
: Pixels to the inch, 10 to 1200 (default 150), for `png` and `pdf`.

-f, --force
: Replace files that exist.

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
| 1 | Something could not be read, converted or written. |
| 2 | Invalid usage. |
| 4 | Output error. |

# EXAMPLES

    pconvert manual.pdf > manual.txt
    pconvert -t png -p1 -d covers book.pdf
    pconvert -o scans.pdf page1.jpg page2.jpg

# SECURITY CONSIDERATIONS

PDF files are parsed and drawn, and images decoded, in a child process (decision 0009); the headers of JPEG files stored as they are are read in the program itself. Converting an encrypted document writes its content unprotected.

# LIMITATIONS

- A page picture is at most 12 megapixels; a warning says when this lowers the resolution.
- CMYK JPEG files cannot be used.
- An image file is at most 64 MiB and a new document at most 1 GiB, held in memory until written.
- PDF pages cannot yet be merged, split or reordered.

# SEE ALSO

pcat(1), pview(1), pinfo(1), iresize(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
