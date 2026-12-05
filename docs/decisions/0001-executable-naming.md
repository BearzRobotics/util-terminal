# 0001: Multicall subcommands use short names, standalone executables use category prefixes

Status: proposed (pending maintainer review)

Context: ai/SPEC.md §5.4 lists terminal utilities named `detect`, `test`, `clipboard` and so on, while §5 gives categories a one-letter prefix. Installed as standalone executables, `test` collides with coreutils `test`, and `detect` is too generic for a `PATH`.

Decision: the multicall binary keeps the short names (`util-terminal detect`). Standalone executables and links use the category prefix (`tdetect`). The mapping lives in `src/command_names.zig`.

Alternatives: short names everywhere (collisions); prefixes everywhere (`util-terminal tdetect` is redundant).

Consequences: two names per terminal command; `-Dcommands` takes the short names; manpages are named by executable.
