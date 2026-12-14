# NAME

pview - read PDF documents in the terminal

# SYNOPSIS

    pview [OPTION]... [FILE]

    pview -h | --help | --version

As part of the multicall binary: `util-terminal pview [OPTIONS] ...`. The standalone executable is `pview`, or with a build prefix such as `-Dprogram-prefix=t`, `tpview`.

# DESCRIPTION

**pview** is a full-screen PDF reader in the manner of MS-DOS Edit: a menu bar (File, View, Search, Notes, Go, Help), drop-down menus, dialogs and a status line, worked by keyboard or mouse. It does not change a document unless told to save notes into it.

In a terminal with Kitty graphics, pages are shown as pictures (the whole page, or its full width with scrolling); otherwise, with **--text**, or inside tmux or screen, as text. Menus and dialogs lie over the picture.

With continuous scrolling (the default), pages follow one another and scrolling moves through them by rows; without it, one page is shown at a time and scrolling past its end turns to the next. The choice is made in the View menu or with **c**, and is remembered.

The page count and bookmarks are read on opening; the text of a page is read when it is first shown as text or searched.

The document is parsed in child processes (decision 0009). Search ignores the case of ASCII letters and wraps round at the end. Matches are marked on the page, in pictures and in text: those on the current line of the match strongly, the others lightly. A phrase broken over two lines is not found. While searching, the status line has controls for the previous and next match and for ending the search.

## Highlights and notes

**h** highlights and **a** attaches a note. During a search they act on the current match. Otherwise a cursor appears, to choose with, much as in a terminal's copy mode:

- On a page shown as a picture the cursor goes from word to word: Left and Right (also **h**, **l**, **b**, **w**) along the text, Up and Down (**k**, **j**) within the column, Home and End (**0**, **$**) to the ends of the line. **v** or Space starts a selection, **V** takes whole lines, and **Enter** or **y** highlights (**a** adds a note). Columns are found from where the words lie, which can guess wrong.
- **x** changes to a box that goes anywhere on the page, whatever its text: for scans, figures and pages whose text is jumbled. The arrows move it a cell at a time (**H**, **J**, **K**, **L** five), **v** fixes a corner and the arrows then stretch it. A page without text starts with the box.
- Shown as text, Up and Down choose whole lines.

Esc or **q** gives up. Dragging the mouse chooses words (lines, as text). A choice stays on one page.

**l** lists the highlights and notes: Enter goes to one, **e** edits its note and **d** deletes it. A highlight with a note has an orange tab in the margin (in page pictures).

They are kept in a file beside the document, named after it with `.notes` added, and the document is not changed. **Notes, Save into the PDF** writes them into the document as PDF annotations, which other readers show; they then leave the notes file. The file keeps its old bytes and gains the annotations at its end. Highlights and notes already in a PDF are shown and listed (marked `[PDF]`), but pview does not edit or delete them.

EPUB books are shown too, laid out on pages of one fixed size, so that page numbers and notes keep their places. **b** lists the contents the file holds (a PDF without such a list has none, even if it prints a contents page). A book's notes cannot be saved into it.

**y** copies the full path of the file to the clipboard (the terminal must allow it, with OSC 52). **P** quits and prints the path on standard output, so `cp "$(pview paper.pdf)" /elsewhere` works. **F2** renames the file, never over another, and **F8** or Delete moves it to the trash after asking. A renamed document takes its notes file along; after moving it to the trash `pview` exits.

# OPTIONS

-t, --text
: Show pages as text.

--password-file=F
: Read the password from the first line of F. Without it, pview asks.

--json-in
: Take the files from JSON records on standard input instead of from operands; see **JSON RECORDS** in util-terminal(1).

-h, --help, --version
: Print help or version to standard output and exit 0.

# KEYS

| Key | Action |
|---|---|
| F10, Alt and a menu's first letter | open a menu |
| Up, Down, k, j | scroll by a line |
| PgUp, PgDn, space | scroll by a screen |
| Left, Right | scroll sideways |
| [ ] | previous, next page |
| Home, End | first, last page |
| Ctrl-G | go to a page |
| Ctrl-F, / | find |
| n or F3, N | next, previous match |
| Esc | end the search; with none to end, quit |
| c | continuous scrolling on or off |
| b | contents |
| h, a, l | highlight, add a note, list them |
| p, w, t | whole page, page width, text |
| Ctrl-O | open another file |
| F1 | list the keys |
| q, Ctrl-C | quit |

A click opens a menu, picks an item or a bookmark and presses a dialog's buttons; the wheel scrolls.

# FILES

`FILE.notes`
: Highlights and notes on FILE. Plain text: a header line, then one mark a line with four fields separated by tabs: page number; places, as `x0,y0,x1,y1` joined by `;`, in fractions of the page from its top left corner; the marked text; the note. In the last two, `\\`, `\t` and `\n` stand for a backslash, a tab and a new line. It is removed when no marks are left.

`$XDG_CONFIG_HOME/util-terminal/pview` (else `~/.config/util-terminal/pview`)
: The scrolling choice, as `continuous=yes` or `continuous=no`.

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

As for pinfo(1). Control characters in the document are shown as `?`, so a file cannot send sequences to the terminal; the same holds for a notes file. A notes file that is not understood in full is never written over. Saving into a PDF replaces the file in one step, keeps its permissions and is refused if it changed since it was opened.

# LIMITATIONS

- Pictures of text with no embedded font need the Liberation fonts.
- A page is drawn when turned to; a complex one takes a moment.
- Alt keys need a terminal that sends them as an escape prefix.
- Character widths come from a short table, so some scripts may not line up.
- Highlights have one colour.
- No copying within pview; use Shift with the mouse to use the terminal's selection.
- Notes cannot be saved into an encrypted or damaged PDF; they stay in the notes file.
- Saving into a signed PDF adds to it after the signature, which a reader may report.
- Saving gives the file a new inode, so other hard links to it keep the old contents.
- A moved or renamed PDF needs its notes file moved with it.

# SEE ALSO

pinfo(1), pgrep(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
