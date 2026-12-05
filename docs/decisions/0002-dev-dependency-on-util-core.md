# 0002: util-core is a path dependency during development

Status: proposed (pending maintainer review)

`build.zig.zon` points at `../util-core`. util-core's own build fetches `regex` and `yaml`, so a first build downloads them. Before a release, replace the path with a pinned release URL and hash, as util-core does for its dependencies.

util-core's public module exports `cli`, `getopt` and `json`, which are reused. It exports no terminal-mode or poll primitives, so `src/terminal/session.zig` calls `std.posix` directly (see its header) until util-core grows them.
