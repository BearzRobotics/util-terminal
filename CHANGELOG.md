# Changelog

## Unreleased

- The Kitty graphics protocol code is now the kitty-zig 0.1.0 package (decision 0014); `NOTICE` lists what the programs use.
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
