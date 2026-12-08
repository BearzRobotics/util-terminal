# 0001: Multicall subcommands use short names, standalone executables carry a `t` prefix

Status: replaced by decision 0013.

Context: ai/SPEC.md lists commands named `icat`, `iinfo`, `agrep`, `detect`, `test` and so on. Installed as standalone executables on `PATH`, many collide with unrelated programs. A scan of the Debian stable file lists found: `icat` (The Sleuth Kit), `iinfo`, `igrep` and `iconvert` (OpenImageIO), `agrep` (glimpse), `aplay` (ALSA), `aview` (aview), and `test` (coreutils). Someone who runs a clashing name expecting the other tool gets the wrong behaviour.

Decision: the multicall binary keeps the short names (`util-terminal icat`). Every standalone executable and link carries the prefix `t`: `ticat`, `tiinfo`, `tigrep`, `tainfo`, `tagrep`, `tvinfo`, `tvthumb`, `tvgrep`, `tdetect`, `ttest`. The mapping lives in `src/command_names.zig`. With this prefix the same scan finds no clash on `PATH` (cmtk ships a `ttest` under `/usr/lib/cmtk/bin`, which is not on `PATH`).

Alternatives: short names everywhere (collisions, as above); a prefix only where a clash is known today (inconsistent, and breaks when someone later installs another package); prefixes in the multicall binary too (`util-terminal tdetect` is redundant).

Consequences: two names per command; `-Dcommands` takes the short names; the full manual page is named by the short name and each standalone name has a short page pointing to it. New commands must be scanned for clashes before they are added.
