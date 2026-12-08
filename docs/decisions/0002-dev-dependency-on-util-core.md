# 0002: Depending on util-core

Status: proposed (pending maintainer review)

`build.zig.zon` pins a util-core release by URL and hash (0.4.0 since 2026-12-07); until then it pointed at the sibling checkout `../util-core`. util-core's own build fetches `regex` and `yaml`, so a first build downloads them. To try unreleased util-core changes, build with `zig build --fork=../util-core`.

util-core's public module exports `cli`, `getopt` and `json`, which are reused. It exports no terminal-mode or poll primitives, so `src/terminal/session.zig` calls `std.posix` directly (see its header) until util-core grows them.
