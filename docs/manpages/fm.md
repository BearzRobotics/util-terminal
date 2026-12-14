# NAME

fm - two-panel file manager

# SYNOPSIS

    fm [OPTION]... [DIRECTORY [DIRECTORY]]

    fm -h | --help | --version

As part of the multicall binary: `util-terminal fm [OPTIONS] ...`. The standalone executable is `fm`, or with a build prefix such as `-Dprogram-prefix=t`, `tfm`.

# DESCRIPTION

**fm** shows two folders side by side, in the manner of Norton Commander, and walks the tree with the arrow keys in the manner of ranger: **Left** goes to the parent folder (towards the root), **Right** goes into the folder under the cursor or opens the file, **Up** and **Down** choose. **Tab** changes panel. A menu bar, dialogs and the mouse work as in pview(1).

Copy and move act on the marked entries, or on the one under the cursor, and offer the other panel's folder as the destination.

**p** turns the other panel into a preview of what the cursor is on: a folder's contents, the start of a text file, details of images, PDFs, audio and video, and, with Kitty graphics, a picture (the image, the first page, the cover or a frame).

Opening a picture, or any file while the preview is on, shows it on the whole screen. The arrows (also **h**, **j**, **k**, **l**, Space and the wheel) go through the files of the folder; **Enter** opens the one shown with its viewer, and **Esc** or **q** returns to the list with the cursor on it. A file with nothing to show is drawn as a sheet of paper with its extension. Pictures need Kitty graphics; without it iview(1) is started instead.

Otherwise opening a file starts the matching viewer: iview(1) for images, pview(1) for PDFs, aview(1) for audio, vplay(1) for video, and `$PAGER` (else `less`) for text. **F4** starts `$VISUAL`, `$EDITOR` or `nano`. A file is never run.

**y** copies the full path of the file under the cursor to the clipboard (OSC 52), and **P** quits and prints it, so `cp "$(fm)" /elsewhere` works. **F2** and **F8** also work in the full-screen view.

# OPTIONS

-a, --all
: Show hidden files from the start.

-t, --text
: No pictures in previews.

--last-dir=FILE
: On leaving, write the active panel's folder to FILE; see **EXAMPLES**.

-h, --help, --version
: Print help or version to standard output and exit 0.

# KEYS

| Key | Action |
|---|---|
| Up, Down, k, j, PgUp, PgDn, Home, End | choose |
| Left, h, Backspace | parent folder |
| Right, l, Enter | enter the folder, or open the file |
| Tab | the other panel |
| Space | mark, and go down |
| * | turn all marks round |
| p, F9 | preview on or off |
| / | jump to a name as it is typed; Down finds the next |
| g | go to a folder by typing its path |
| +, - | mark or unmark the names matching a pattern with `*` and `?` |
| ! | a shell (`$SHELL`) in this folder; leaving it returns |
| Ctrl-U | swap the panels |
| F3, v | view |
| F4, e | edit |
| F5, c | copy |
| F6, m | move |
| F2, r | rename |
| F7, n | new folder |
| F8, d, Delete | move to the trash |
| . | show or hide hidden files |
| s | sort by name, size, time |
| ~ | home folder |
| = | the same folder in the other panel |
| Ctrl-R | read the folders again |
| F10, Alt and a menu's first letter | menus |
| F1, ? | list the keys |
| q, Esc, Ctrl-C | quit |

In a typed field, Left, Right, Home, End, Backspace and Delete edit and Ctrl-U empties it. A folder visited again has the cursor where it was left. A long name loses its middle, not its extension.

A click chooses; a click on the chosen entry of the active panel opens it. The words along the bottom can be clicked.

# SAFETY OF FILE OPERATIONS

- If something is already at a destination, **fm** asks first: replace, skip or cancel. Folders are merged. A folder never replaces a file, nor a file a folder.
- Symbolic links are copied and moved as links, never followed.
- A folder is not merged into a folder that holds it, and a link does not replace the file it leads to.
- A copied file appears only when complete. A move to another file system removes each file only after it has been copied.
- **Esc** or Ctrl-C stops a running copy or move; what was already done stays done.
- Deleting is only moving to the trash (freedesktop.org Trash specification), from which a desktop file manager can restore. The root, the home folder and the trash itself are refused. There is no permanent delete. With `HOME` unset, empty or relative there is no home trash, and nothing is moved. A `files` or `info` folder that is a link is followed; if the trash cannot be written, that is said, and no other trash is used instead.
- A new copy is readable only by its owner until it is complete and takes the source's permissions.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Quit normally. |
| 2 | Invalid usage, or a folder named could not be opened. |
| 4 | Terminal I/O error. |

# ENVIRONMENT

PAGER, VISUAL, EDITOR, SHELL
: Programs for viewing text, editing and the **!** key. Words separated by spaces are taken as arguments; no shell is used.

XDG_DATA_HOME
: The trash is `$XDG_DATA_HOME/Trash`, else `~/.local/share/Trash`.

NO_COLOR
: If set, use bold, underline and reverse video only.

# EXAMPLES

    fm ~/Pictures /media/backup

Leave the shell in the folder where fm was quit:

    f() { t=$(mktemp) && fm --last-dir="$t" "$@" && cd -- "$(cat "$t")"; rm -f -- "$t"; }

# SECURITY CONSIDERATIONS

Control characters in names and previews are shown as `?`. Pipes, sockets and devices are never opened. Images and PDFs are decoded in child processes; video details come from ffprobe and ffmpeg. A preview reads the file the cursor rests on, so turn it off (**p**) in folders of files you do not trust to be read at all.

# LIMITATIONS

- Pictures need Kitty graphics outside tmux and screen; otherwise previews are text.
- One operation at a time; the screen waits while it runs.
- No archive browsing, permissions editing, bookmarks, tabs or restoring from the trash yet.
- Ownership, extended attributes and hard links are not preserved by copies.
- Files on another file system go to `.Trash-UID` at its top, which must be your own and not writable by others; the shared `.Trash` folder is not used.

# SEE ALSO

iview(1), pview(1), aview(1), vplay(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
