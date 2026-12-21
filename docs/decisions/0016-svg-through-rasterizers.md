# 0016: SVG is drawn by an external rasterizer

Status: accepted

## Decision

SVG files are recognised by their content (`<svg` after an optional byte order
mark, XML declaration, comments and doctype) and drawn by the first of
`rsvg-convert`, `resvg`, `inkscape` and `magick` that is installed and accepts
the file (`media/image/external.zig`). The file goes in on standard input (a
file in memory), a PNG comes out on standard output and is decoded as any PNG.
The picture is drawn at its own size, transparent where nothing is painted.

`icat --background=#rrggbb` fills the see-through parts of any picture with a
colour, so that transparent SVGs (and PNGs) can be seen on a dark or light
terminal. With it set, a PNG is decoded and not sent as the file.

## Why

- A correct SVG renderer (CSS, text, filters, gradients) is far larger than
  everything else in the image code; decision 0007 already settles that such
  work goes to a program of its own.
- The rasterizers are tried safest first: `rsvg-convert` and `resvg` do not
  load files named in the SVG; `inkscape` and `magick` are fallbacks.

## Consequences

- Without one of the four programs an SVG is reported as undecodable.
- `iinfo` and `igrep` read an SVG's size from its `width`/`height` or `viewBox` (percentages are skipped).
