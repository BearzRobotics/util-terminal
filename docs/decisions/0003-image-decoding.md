# 0003: Image decoding uses dkde's vendored, patched zigimg

Status: proposed (maintainer suggested reusing dkde's image library; stb_image was named as an acceptable alternative)

## Context

Kitty accepts PNG undecoded (`f=100`) but every other format, and the Sixel and ANSI backends, need decoded pixels (ai/SPEC.md §9 keeps decoding separate from protocols). Zig's standard library has no image decoders. Options (ai/AGENTS.md §7):

1. **zigimg, as vendored in dkde** (`third_party/zigimg`): MIT, pure Zig, builds with Zig 0.17.1, covers PNG, JPEG (baseline and progressive), GIF, BMP, QOI, TGA, TIFF, PCX, netpbm. dkde carries fuzz-found fixes that upstream lacks.
2. **stb_image** (dkde also vendors v2.30 for JPEG): public domain, one C file built by `build.zig`; PNG, JPEG, GIF, BMP, TGA, PSD, HDR, PIC, PNM. C code: a memory-safety bug is not caught by Zig's safety checks.
3. **New decoders in Zig**: most control, most work; not justified while a vetted library exists.

## Decision

Use option 1, vendored as a path dependency with the same patches, and restrict it the way dkde's `imgcodec` does: allowlist of formats (PNG, JPEG, GIF, BMP, QOI, netpbm), header-declared pixel count checked against `max_pixels` before allocation, and a per-decode arena. dkde's notes (PARSE-014) show TIFF, TGA and PCX can still panic, so they are not exposed.

Neither library reads WebP or SVG; they are reported as unsupported. Found by testing: zigimg's BMP reader accepts only V4/V5 info headers (`third_party/zigimg/src/formats/bmp.zig`, `read`), so ordinary 40-byte-header BMPs are refused; a small BMP reader of our own is a possible follow-up.

stb_image stays available as a later addition (for example as a second JPEG decoder) if zigimg proves too slow or too fragile.

## Consequences

- No C toolchain or system library is needed.
- `third_party/zigimg` must be kept in step with dkde's copy by hand; `PROVENANCE.util-terminal.md` records the source commit.
- **Isolation:** as in dkde, on Linux the decoder runs in a forked child that writes pixels into shared anonymous memory (`runIsolated` in `src/media/image/decode.zig`). A panic, a kill or exhausting the CPU limit (60 s, RLIMIT_CPU) ends only the child, and the file is reported as undecodable. If no child can be made (a sandbox forbids fork or mmap) the decode runs in-process; on other operating systems it always does. Tests cover the child's success, a simulated panic, error propagation and the in-process path; they do not exercise real zigimg panics, because none is known for the allowlisted formats at the vendored commit. Memory exhaustion by a hostile file is bounded by the 100-megapixel header check, not by the child.
- Decoded images are held as RGBA (4 bytes per pixel, up to 400 MB at the limit); a resize step (`iresize`, or scaling in the renderer) should precede sending very large images.
