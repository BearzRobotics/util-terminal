# 0010: A two-panel file manager (`fm`)

Date: 2026-12-07. Status: accepted; asked for by the maintainer.

## Context

The viewers and converters work on single files. Finding, previewing and moving files still needed other programs.

## Decision

`fm` shows two panels (Norton Commander), walks the tree with Left and Right (ranger), and can turn the second panel into a preview. It starts the existing viewers as separate programs rather than embedding them. File operations are in `src/files/`, which knows nothing about terminals and is tested on temporary folders.

Deleting means moving to the freedesktop.org trash. There is no permanent delete: a slip in a file manager should always be recoverable.

## Alternatives

- Three columns, as ranger and yazi: better for browsing, weaker for moving between two folders. The arrow-key walk was taken from them.
- A worker thread for copies: not yet; the screen shows progress and Esc stops, with much less to get wrong.

## Consequences

Not in ai/SPEC.md's command lists, which predate it. Long operations block the interface. Archive browsing, bookmarks, tabs and restore can be added later.
