# 0015: EPUB books with ebook-zig

Date: 2026-12-08. Status: accepted (the maintainer asked for it).

## Decision

- Read books with ebook-zig and draw their pages with pdfrender-zig's `ebookrender`, both in a forked child like PDF (0009).
- Pin the ebook-zig release that pdfrender-zig pins (0.1.0-rc.5 today), so a program holds one copy.
- EPUB only for now. A book has no fixed pages, so the content documents in reading order ("chapters") take their place in `pinfo`, `pgrep` and `pcat`.
- A ZIP file is tried as a book; no PDF starts as a ZIP does.

## Later

MOBI, AZW3 and DAISY are read by ebook-zig too and can be allowed once tried. Its newer releases add FictionBook and comics.
