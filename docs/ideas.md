# Ideas not yet in the spec

Candidates raised during development (2026-12-05). They are not commitments; each needs a decision record before work starts. Order within a group is roughly by value for effort. Every data-reporting command keeps text as the default and offers `--json` (ai/SPEC.md §5.5).

## Images

- `iinfo`: EXIF (camera, lens, date, orientation, GPS), ICC colour profile name, DPI, animation frame count and duration, GIF/BMP/WebP alpha.
- `igrep`: filters on those fields (`--taken-after`, `--camera`, `--has-gps`), `--sort`, `--format-string`, JSON input (`--from-json`) so it can filter what `iinfo -j` wrote.
- `igrep --duplicates`: near-duplicate detection by perceptual hash. Needs decoding, so it runs in the child-process isolation (decision 0003).
- `icat --grid` (contact sheet) and reading a file list from `igrep -0`.
- `iconvert`, `iresize`, `ithumb` (already in the spec) built on the same decoder; thumbnails could follow the freedesktop thumbnail cache so other programs reuse them.
- `test`: visual checks with a labelled test card the user confirms by eye.

## Video (needs a decoder decision first; pure-Zig container parsing needs no decoder)

- `vinfo`: container, duration, streams (codec, resolution, frame rate, bit rate, colour space), chapters and tags, read from container headers (MP4/MOV, Matroska/WebM, AVI, Ogg) without decoding.
- `vgrep`: filter by duration, resolution, codec, frame rate, orientation, has-audio, has-subtitles; same `--json`/`--from-json` pairing as `igrep`.
- `vthumb`: first-frame and keyframe thumbnails, plus a storyboard strip (N evenly spaced frames in one image) for `icat`.
- `vplay`: frame-by-frame playback over Kitty graphics using shared-memory transmission where available; audio later and optional.
  - Design constraints from dkconsole's maintainers (from reading its code, not measured): never send PNG frames (the console decodes each in a child process and waits, so big frames stall it and drop input); send raw RGBA (`f=32`), one image id replaced each frame, at a small size (about the on-screen size, not the video size); the `a=f` animation commands show only the first frame there. Frames are scaled by the CPU on every redraw and the image store is limited (256 MB), so a new id per frame would exhaust it.
  - Benchmark first: `ttest bench` sends raw frames at a few sizes and rates (for example 640x360, 960x540, 1360x768 at 10, 30 and 60 fps), each followed by a DA1 query, and reports frames per second actually acknowledged and the longest stall. Both sides can then say what is realistic before `vplay` is built.
- `vview`: a browser over a collection: storyboard preview, metadata panel, filter bar.
- Subtitles: list and extract embedded tracks (`vinfo --subs`), SRT/WebVTT to text.
- Cheap wins that need no decoding: chapter listing, cover-art extraction, duplicate detection by duration and size.

## Documents (pdf-zig is the intended PDF library; its security has not been independently reviewed, so parsing runs in the child-process isolation)

- `pinfo`: page count and sizes, title/author/dates, page labels, attachments, encryption and signature status (pdf-zig reads signatures and validation level), PDF version, fonts used and whether embedded, tagged-PDF flag.
- `pgrep`: search text with page numbers and context, regular expressions through util-core, `--json` with page and position, `--from-json` to refine a previous result.
- `pcat`: render a page range with the best graphics protocol, text-only fallback with layout preserved, `--page`, `--fit-width`.
- `pview`: interactive viewer: page navigation, zoom, search, outline (bookmarks) sidebar, links via OSC 8.
- `pconvert`: PDF to text, to images (one per page), and images to PDF.
- Extras: `pimages` (list/extract embedded images), `pattach` (list/extract attachments), `poutline` (print the bookmark tree), `pdiff` (text diff of two documents), form fields listing (`pforms`).
- Other formats later: EPUB, Markdown, plain-text paging with the same viewer.

## Image transmission (accepted 2026-12-05, to build)

How we send pixels to Kitty today: PNG files go through unchanged (`f=100`); every other format is decoded in the child process and sent as inline base64 RGBA (`f=32`) at full size, with no scaling, compression, or shared memory. kitten icat instead sends raw pixels through shared memory (`t=s`) because it has already decoded and resized them and shares a machine with the terminal. In order:

1. Scale before sending: shrink to the target cells times the terminal's cell pixel size before transmission. Biggest win; also needed for the tmux large-image misplacement. Do together with `icat --grid`, which needs thumbnails anyway.
2. Local shared-memory or file transmission (`t=s`, `t=t`) when `detect` shows the terminal is on this machine (no SSH, no tmux); inline otherwise. Needed before `vplay`.
3. Optional zlib compression (`o=z`) for remote links; the standard library has a compressor.
4. Raw RGB (`f=24`) when the image has no alpha, a quarter less data.
5. Keep PNG passthrough for PNG files that already fit the target size: the cheapest case.

## Audio (see ai/SPEC.md §5.6)

- `aplay`, `ainfo`, `agrep`, `aview`, `athumb`, `aconvert`, `awave` as in the spec; `miniaudio` is vendored for output, `ffmpeg` decodes to PCM as a child process.
- `ainfo`: pure Zig tag readers for MP3 ID3, FLAC, Ogg, MP4 atoms and WAV; ReplayGain, cover art presence, chapters.
- `agrep`: filter by tags, duration, sample rate, channels, bit depth, lossless or lossy; same `--json`/`--from-json` pairing as `igrep`.
- `awave`: waveform and spectrogram drawn through the image path.

## Terminal

- `test`: protocol checks for Sixel and iTerm2 once those backends exist; OSC 52 and OSC 8; mouse reporting; synchronized output.
- `detect --watch`: re-probe after a terminal resize or attach, useful inside tmux.
- `hints`, `clipboard`, `unicode`, `themes`, `fonts` as listed in the spec.
