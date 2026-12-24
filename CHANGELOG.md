# Changelog

## 0.1.0-rc.9 (pre-release)

- util-core 0.7.0 (was 0.6.2), with regex-zig 0.9.0 underneath. No source changes were needed here; what changed in the library is in util-core's changelog.

## 0.1.0-rc.8 (pre-release)

- `icat` shows SVG files, drawn by `rsvg-convert`, `resvg`, `inkscape` or `magick` (decision 0016), and has `-b, --background=#rrggbb` to fill see-through parts of any picture.
- `iinfo`, `igrep` (`-f svg`) and `iview` know SVG: the size comes from its `width`/`height` or `viewBox`.

## 0.1.0-rc.7 (pre-release)

- util-core 0.6.2 (was 0.6.0) and kitty-zig 0.2.1 (was 0.2.0).
- **Fixed:** every program but `pgrep` accepts `-h` as `--help` (it was refused with status 2); in `pgrep`, `-h` stays `--no-filename` as in grep, and `--help` is the only help flag (documented). `testdata/check.sh` checks both.
- `zig fmt` run over `src` (formatting only).

## 0.1.0-rc.6 (pre-release)

- pdf-zig 0.14.0 (was 0.13.0), pdfrender-zig 0.3.0-rc.9 (was rc.5) and ebook-zig 0.1.0-rc.9 (was rc.7).
- **Fixed:** `pview` and `fm` no longer show a dark strip beside a page or picture whose size is not a whole number of cells; it is padded with its own paper colour.

## 0.1.0-rc.5 (pre-release)

A release of fixes from a review of the whole code base.

- **Fixed, data safety:** a converted file could replace its own input or the result of an earlier input of the same run (the run now refuses, naming both); `pconvert` writes beside the result and renames; moving a folder or file across disks keeps its times and no longer copies setuid or setgid bits; replacing a file by a link no longer loses the file if the link cannot be made; a failed trash no longer leaves an empty `.trashinfo`; the trash guard also holds when the home folder is reached through a link; deep folders no longer overflow the stack on copy; folders can be renamed and trashed where the file system has no atomic rename-without-replace; `fm` children no longer write into captured output.
- **Fixed, `pview`:** deleting the last note panicked; a failed open took over the path and password of the open file; long notes can be read (wrapped, scrolling); a click in a narrow dialog panicked; status messages show while searching; a notes file that cannot be kept whole (invalid text, extra fields) is left alone and locked instead of being cut; the notes file follows links and keeps its mode; renaming no longer overwrites another notes file; text of an EPUB is read once per chapter, not once per page; the keys dialog columns line up.
- **Fixed, images:** `iview` brought a trashed file back after cache eviction; `igrep` read only 4 KiB of a header; `ithumb` URIs now match glib's, so thumbnails are shared; animated GIFs were refused as over 100 megapixels; `iinfo` reads pipes and process substitutions; `icat` no longer panics in tmux with a large header and `-w`, sends iTerm2 JPEGs fitted, and with both `-w` and `-H` fits the picture inside the box instead of stretching it; tall or wide pictures are no longer squashed; large metadata is no longer decoded in quadratic time; the large view of `iview` fills the terminal, not twice the picture.
- **Fixed, audio and video:** huge durations and bit rates from crafted files no longer panic; large covers no longer hide Ogg and FLAC tags; `agrep` ignores case beyond ASCII (Latin, Greek, Cyrillic) and no longer keeps whole file heads when sorting; `vplay` plays the stream it chose; `vthumb` finds a frame when the audio outlasts the video; SIGTERM and SIGHUP stop a running conversion's `ffmpeg`; the length of a VBR MP3 without a Xing header is estimated from frames, not guessed; `vconvert` keeps the first video and the audio tracks and says which streams it drops; a missing output folder is named instead of `ffmpeg`'s errors; missing and unreadable files are reported the same way by all tools; each input of a contact sheet is limited to files.
- **Fixed, terminal tools:** Ctrl-C ends a viewer in the normal way; `test bench` fails when the terminal never answers; `test keyboard` and `test mouse` put the modes back when interrupted; `test screen` leaves the cursor where it was; `test input` names the keypad, F13 to F35, media, hyper and meta keys; `fonts` goes on past unreadable folders, lists linked files once, and no longer multiplies memory on large collections; `hints` is no longer quadratic on long bracket runs, keeps regex matches whole, and finds `::1`, zones, prefixed digests and ranges; the status line of `iview`, `vview` and `aview` is cut to the window and no longer hides its text under the counter; a Kitty `clipboard copy` that is not answered no longer blames the read permission.
- **Fixed, build:** the exported module links the audio C code; a subset build holds only the commands asked for.
- Known and left: `test visual` can fail the crop question on terminals that smooth small pictures (Ghostty); `pview` and `fm` show a dark strip where a picture does not fill a whole cell.

## 0.1.0-rc.4 (pre-release)

- util-core 0.6.0 (was 0.5.0).
- pdf-zig 0.13.0, pdfrender-zig 0.3.0-rc.5 and ebook-zig 0.1.0-rc.7: PDF colours with a calibrated or ICC space are converted as they say, soft hyphens are no longer shown, and EPUB books follow more of their CSS (hidden page numbers and running headers are left out).
- **Fixed, security:** control characters from the C1 range, and bytes that are not UTF-8, reached the terminal from image, audio and video metadata and file names; `ithumb` and `iresize` wrote through symbolic links; a copy of a private folder or file was open to others while it was being made; the trash of another disk was used even if others owned or could write it.
- **Fixed, trash and files:** with `HOME` unset or empty a trash was made in the current folder; a linked trash folder sent files to another trash without saying so; moving a file onto another name of itself was reported as done; viewers given a folder passed over links to files.
- **Fixed:** the terminal was left raw after SIGTERM or SIGHUP; viewers kept a processor busy after the terminal hung up; keys split across two reads became stray letters, and a sideways wheel scrolled; a covered wide character shifted the rest of its row.
- **Fixed:** `vthumb --tiles` crashed on huge numbers; MP3s with large cover art were "not recognised"; a killed `aplay` or `aview` left its decoder behind; a tiny damaged image could take over a gigabyte of memory; `vinfo --help` did not name `--all`.
- Tests that were never run now run, and weak ones check what their names say.

## 0.1.0-rc.3 (pre-release)
- util-core 0.5.0 (was 0.4.1).

- `iinfo --all` lists all the metadata of an image (every EXIF tag, XMP, IPTC, PNG text chunks, JPEG and GIF comments, colour profile), custom keys included; `igrep --meta=KEY[=TEXT]` and `--meta-text=TEXT` search it. A shared metadata list and search live in `media/meta.zig`.
- The same for audio (`ainfo --all`, `agrep --meta`: every ID3v2 frame, Vorbis comment and WAV INFO item), video (`vinfo --all`, `vgrep --meta`: all container and stream tags) and documents (`pinfo --all`, `pgrep --meta`: every key of a PDF's Info dictionary, its XMP, and the fields of an EPUB).
- Esc quits `fm` and `pview` too (in `pview` after ending a search or choice), as it already did in the other viewers' lists.

## 0.1.0-rc.2 (pre-release)
- `vplay` and `vview` print the controls (Space, q, Esc) on the bottom row, under the picture.
- util-core 0.4.1 (was 0.4.0).

- `vplay` and `vview`: frames no longer flash (two image ids are used in turn, so a picture is always on screen), and the default frame width is 960 pixels instead of 640; `--width` changes it.

- `vplay` and `vview`: the picture is centred with black around it, and the opening frames are no longer skipped while ffmpeg starts.
- `iview`, `vview`, `aview` and `pview`: **y** copies the file's path, **P** quits and prints it, **F2** renames, **F8** moves to the trash. `fm` has **y** and **P** too, and renames and trashes from its full view.
- `vplay`, `vview`, `aview` and `aplay` no longer freeze when playback is stopped before the end.
- `vplay`'s summary says how the frames were sent.
- `pview` shows EPUB books as pages, with contents, search, highlights and notes; `fm` previews and opens them. "Bookmarks" is now called "Contents".
- `pview`: highlighting chooses words with the keyboard and keeps to its column, and **x** puts a box anywhere on the page.
- EPUB books: `pinfo`, `pgrep` and `pcat` read them, with chapters in place of pages (decision 0015).
- WebP, interlaced PNG and CMYK JPEG are shown, decoded by `ffmpeg` when it is installed.
- `fm`: opening a picture, or any file with the preview on, fills the screen, and the arrows go through the folder.
- `iview FILE` can step through the other pictures of the file's folder.
- pdf-zig 0.12.0 and pdfrender-zig 0.3.0-rc.4 (which also draws the "fi" ligature): mesh shadings, transparency groups with soft masks and clipping to text are now drawn. `NOTICE` and `pview`'s About box name both, as their licence asks.
- **Fixed:** `test screen` failed a correct Kitty on both autowrap checks; `hints` kept the `)` of a Markdown link, and copied after a mistyped capital; `clipboard paste -T` succeeded silently for a type that is not there; the documented `hints` tmux binding pasted a newline.
- `util-terminal --help` lists the commands; `--version`, `-h` and `help` work.
- **Fixed:** turned (phone) and non-square-pixel video played squashed; cover art counted as video; arrow keys quit `vplay` and keys typed during playback were lost; a conversion starting past the end made an empty file.
- **Fixed:** `igrep --orientation` ignored EXIF turning; the viewers cut error messages at the start and left gaps in the status line.
- `iview`, `aview`, `vview`: numbers in names sort as numbers; Esc clears a filter before quitting.
- **Fixed, originals could be lost:** `ithumb -o`, `iresize -f -o` and `pconvert -f -o` could write over their own input.
- **Changed:** `ithumb`, `athumb` and `vthumb` keep an existing `--output` file unless `--force` is given; `iresize` and `ithumb` refuse to put PNG data in a file named as another format; `iconvert` refuses `-`.
- **Fixed, `fm` could lose data:** copying or moving a link over the file it leads to; merging a folder into one that holds it; and copying to a folder that had vanished, which made a file of its name.
- **Fixed:** the trash did not work for files on any file system but the home folder's.
- **Fixed in `fm`:** a name with a line break could rewrite a dialog; long names and messages were cut off.
- `fm`: editing within typed fields, the cursor remembered per folder, go to a folder (`g`), mark by pattern (`+`, `-`), a shell here (`!`), swap panels (Ctrl-U), conflicts listed by name.
- The Kitty graphics protocol code is now the kitty-zig 0.2.0 package (decision 0014); `NOTICE` lists what the programs use.
- `test colors`, `test text` and `test input`: which colours and styles the terminal registers, sample sheets to judge by eye, and keys and mouse events shown as they arrive.
- `awave --spectrogram`: loudness by frequency over time, as a picture, as text or as JSON.
- pdfrender 0.3.0-rc.2, now under the LGPL with a linking exception.
- **Changed:** programs are installed under their own names (`icat`, not `ticat`); `-Dprogram-prefix=t` gives the prefixed names (decision 0013).
- **Licence:** the library is now LGPL-2.1-or-later with the Simple Library Usage exception; the programs stay GPL-2.0-or-later (decision 0012).
- `fonts show` draws OpenType fonts with CFF outlines (`.otf`).
- `--json-in` on the commands that take lists of files, and `--json=lines` on those that write listings (decision 0011).
- JSON file records have `path` (and `path_bytes` for names that are not UTF-8); `pinfo` adds `created_epoch` and `modified_epoch`; counts say `"total": true`.
- **Changed:** `fonts list --json` writes one array. For one object a line, as before, use `--json=lines`.
- Description files for structured shells are installed in `share/structured/`.
