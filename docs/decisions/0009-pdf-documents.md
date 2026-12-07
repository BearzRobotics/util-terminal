# 0009: PDF reading with pdf-zig, in a child process

Date: 2026-12-06. Status: accepted for `pinfo` and `pgrep`.

## Context

The document tools need a PDF reader. pdf-zig (the maintainer's library, LGPL-2.0-or-later, no dependencies) is the intended one. Its README states that its security has not been independently reviewed, and PDF files are untrusted.

## Decision

- Depend on the sibling checkout `../pdf-zig`, as for util-core (0002). Pin a release URL and hash before releasing.
- Read the file in the parent and parse it in a forked child (`media/document/isolate.zig`), with RLIMIT_CPU (60 s) and RLIMIT_AS (4 GiB). The child sends its finished output back through a pipe, bounded at 64 MiB.
- `pinfo` and `pgrep` need no drawing: text extraction runs with graphics off.

## Alternatives

- Poppler's `pdfinfo` and `pdftotext` as external programs: mature, but a runtime dependency, and no basis for a viewer that needs positions.
- Parsing in-process: one bad file would end a recursive search.
- A seccomp or Landlock sandbox: worth adding; the fork gives crash containment only.

## Open

pdf-zig produces a display list and draws nothing. `pcat` (as pictures) and `pview` need a rasterizer. dkde has one (`src/pdfrender`, over Cairo or z2d); whether to share it, vendor it or write one is not decided.
