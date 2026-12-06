# Test files

Small files for trying the tools and for scripted checks. Everything here is made by `generate.sh` from test patterns and generated tones. Nothing is downloaded or copied from anywhere, so there is no one else's picture, music or film in it, and the files carry the project's licence (GPL-2.0-or-later). Keep it that way: add files by extending `generate.sh`, not by dropping in found ones.

Rebuild with `testdata/generate.sh` (needs `ffmpeg` and ImageMagick's `magick`). Check the tools against the files with `zig build check-testdata` (or `testdata/check.sh` after `zig build`).

| Path | What it is |
|---|---|
| `image/pattern.{png,jpg,gif,bmp,tiff,tga,pcx,webp}` | The same 64x48 colour-bar test pattern in each format |
| `image/alpha.png` | 32x32 red disc on a transparent background |
| `image/big.png` | The pattern at 256x192 |
| `image/anim.gif` | Four-frame animated GIF, 48x32 |
| `audio/tone.{wav,flac,mp3,ogg,opus}` | One second of a 440 Hz tone; all but WAV carry title, artist and album tags |
| `audio/cover.{flac,mp3,ogg,opus}` | The tone with the 64x48 pattern stored as its cover picture |
| `video/pattern.{mp4,webm}` | Two seconds of 160x90 test pattern at 15 frames/s (the MP4 has a tone and a title) |
| `broken/empty.png` | Zero bytes |
| `broken/truncated.{png,flac,wav}` | Real files cut short |
| `broken/png-named-jpg.jpg` | A PNG with a `.jpg` name: the content decides, not the name |
| `broken/text-named.png` | Text with a `.png` name |
| `broken/huge-claim.png` | A 68-byte PNG whose header claims 60000x60000 pixels; decoders must refuse it |

Total size is about 220 KiB.
