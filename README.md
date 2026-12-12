# util-terminal

Library-first terminal utilities and protocol implementations in Zig. See `ai/SPEC.md` for the specification and `ai/AGENTS.md` for engineering standards.

Status: early. Working:

- Terminal: `detect`, `test` (Kitty graphics and keyboard checks, and `test visual` for checks you confirm by eye).
- `clipboard` copies and pastes through the terminal (OSC 52 and Kitty's protocol), also over SSH.
- `hints` puts labels on the URLs, paths and hashes in terminal output, to pick one by typing.
- `themes` browses and previews Ghostty, Kitty and Xresources colour themes, tries them on the terminal and converts them.
- `fonts` lists installed fonts, says what is in one and draws a sample.
- `unicode` searches characters by name and says what characters are.
- Images: `icat` (Kitty, iTerm2 or Sixel graphics, else characters; tmux passthrough, `--grid` contact sheets), `iinfo` (headers, EXIF, density, ICC, frames), `igrep` (filters, `--sort`, `--format-string`, `--duplicates`, JSON in and out).
- Image browsing: `iview` (list, details and a preview; Enter for a large view, space for the next).
- Image thumbnails and resizing: `ithumb` (the shared freedesktop thumbnail cache, reused by file managers) and `iresize` (PNG copies; the original is never changed).
- Video and audio files: `vinfo`, `vgrep`, `vthumb` (need `ffprobe` and `ffmpeg` from FFmpeg).
- Video conversion: `vconvert` (MP4, WebM, Matroska and GIF, with ffmpeg).
- Image conversion: `iconvert` (PNG, JPEG, WebP, GIF, BMP, TIFF, QOI, PPM; ffmpeg for all but PNG).
- Audio conversion: `aconvert` (MP3, M4A, Ogg Vorbis, Opus, FLAC, WAV, with ffmpeg), keeping tags and covers.
- Video browsing: `vview` (list, details and a frame strip for the selected video; Enter plays it).
- Video playback: `vplay` (frames from ffmpeg, with Kitty graphics or made of characters; no sound yet).
- Audio playback: `aplay` (WAV, FLAC and MP3 through vendored decoders in a child process, other formats through ffmpeg if installed; sound through miniaudio).
- Audio files: `ainfo` reads WAV, FLAC, MP3 and Ogg tags and stream data in pure Zig, with no other program.
- `awave` draws a waveform (a Kitty picture, or block characters; `--json` gives the peaks).
- `aview` browses audio (list, tags, cover picture, queue and playback).
- `athumb` shows or extracts the cover picture of FLAC, MP3, Ogg and Opus files.
- `agrep` filters audio by tags, duration, sample rate, codec and more; `--json` and `--from-json` pair it with `ainfo`.
- PDF documents: `pinfo` (pages, metadata, bookmarks, signatures counted but not verified) and `pgrep` (search page text, recursive, JSON). They use pdf-zig, parsing each file in a child process.
- PDF printing: `pcat`, pages as pictures with Kitty, iTerm2 or Sixel graphics, else as text.
- PDF conversion: `pconvert`, pages to text or PNG files, and images to a PDF.
- File management: `fm`, two panels with arrow-key navigation of the tree, previews, and copy, move, rename and trash.
- PDF reading: `pview`, a full-screen viewer in the manner of MS-DOS Edit (menus, dialogs, mouse); pages as pictures with Kitty graphics, else as text. Highlights and notes are kept in a file beside the PDF, and can be saved into it as annotations.

Command names below are used both for the multicall subcommands (`util-terminal icat`) and for the standalone programs (`icat`).

**Names that clash.** Other software uses some of these names: `test` (coreutils), `pgrep` (procps), `aplay` (ALSA), `icat` (The Sleuth Kit), `iinfo`, `igrep` and `iconvert` (OpenImageIO), `agrep` and `aview`. If you install into a directory searched before the system's, build with a prefix:

    zig build -Doptimize=ReleaseSafe -Dprogram-prefix=t    # ticat, tpgrep, ttest, ...

## Install

Building needs Zig 0.17.1. The release tarball holds every dependency, so it builds offline. Build as your own user (a root account usually has no Zig), then copy the result into `/opt`:

    wget https://github.com/BearzRobotics/util-terminal/releases/download/v0.1.0-rc.6/util-terminal-0.1.0-rc.6.tar.gz
    echo "576091c279a0263275ffc4e2cde1acb855367e973b2f427178a0a2b0175b561e  util-terminal-0.1.0-rc.6.tar.gz" | sha256sum -c -
    tar xzf util-terminal-0.1.0-rc.6.tar.gz
    cd util-terminal-0.1.0-rc.6
    zig build --system zig-pkg -Doptimize=ReleaseSafe --prefix "$PWD/stage"
    sudo mkdir -p /opt/util-terminal
    sudo cp -a stage/. /opt/util-terminal/

Then put the commands on your `PATH` after the system directories, so the system's own `test`, `pgrep` and the others keep winning (see the clashing names above), in `~/.profile` or `~/.bashrc`:

    export PATH="$PATH:/opt/util-terminal/bin"

Without `sudo`, use `--prefix "$HOME/.local/util-terminal"` and add its `bin` directory instead. `ffmpeg` and `ffprobe` are needed only for video, WebP and some audio. To remove it, delete `/opt/util-terminal` and the `PATH` line.

Text output is the default and `--json` is optional on every command that reports data. Planned work is in `docs/ideas.md`.

    zig build                 # commands in zig-out/bin
    zig build test            # -Dtest-filter=TEXT runs the tests whose name holds TEXT
    zig build check-testdata  # run the built commands over testdata/
    zig-out/bin/util-terminal detect

## License

The library (the `util_terminal` module) is LGPL-2.1-or-later with the Simple Library Usage exception, so a program built on it can choose its own licence if it says prominently that it uses util-terminal (see `LINKING-EXCEPTION`). The programs are GPL-2.0-or-later. See `LICENSE`.

The packages the library links have their own licences (`NOTICE` names them). Some releases pinned today are still under the GPL (util-core), which a program linking it must follow until we move to a relicensed release.
