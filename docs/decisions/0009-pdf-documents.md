# 0009: PDF reading with pdf-zig, in a child process

Date: 2026-12-06. Status: accepted.

## Context

The document tools need a PDF reader. pdf-zig (the maintainer's library, LGPL-2.0-or-later, no dependencies) is the intended one. Its README states that its security has not been independently reviewed, and PDF files are untrusted.

## Decision

- Pin the pdf-zig 0.11.0 release by URL and hash: the one pdfrender-zig uses, so a program holds one copy.
- Draw pages with pdfrender-zig 0.1.1 (the renderer split out of dkde; z2d rasterizer, no Cairo), in the same kind of child process.
- Read the file in the parent and parse it in a forked child (`media/document/isolate.zig`), with RLIMIT_CPU (60 s) and RLIMIT_AS (4 GiB). The child sends its finished output back through a pipe, bounded at 64 MiB.
- `pinfo` and `pgrep` need no drawing: text extraction runs with graphics off.

## Alternatives

- Poppler's `pdfinfo` and `pdftotext` as external programs: mature, but a runtime dependency, and no basis for a viewer that needs positions.
- Parsing in-process: one bad file would end a recursive search.
- A seccomp or Landlock sandbox: worth adding; the fork gives crash containment only.

## Page pictures

`pview` draws one page at a time to RGBA (at most 12 megapixels) and sends it with the methods of 0008; without shared memory it compresses even locally (pages are mostly flat colour, and dkconsole takes direct transmission only). The picture is placed only on cells no menu or dialog covers, in up to a few cropped blocks: drawing order between pictures and text differs between terminals (dkconsole draws pictures above all text), so pview does not rely on it. Text with no embedded font uses the Liberation fonts if installed. Faults in drawing are reported to pdfrender-zig, not patched here.

Search matches are painted onto a copy of the drawn page, at the places pdf-zig's text layout gives (found in a child, like everything else), so moving between matches does not draw the page again.

## Conversion

`pconvert` makes text and PNG files from PDFs as above, and PDFs from images with pdf-zig's writer (no PDF code of its own). JPEG files are stored unchanged, with the EXIF orientation applied by the page's transformation, so nothing is lost to encoding again. A failed image means no document, so that pages are never silently missing.
