# 0012: LGPL library, GPL programs

Date: 2026-12-07. Status: accepted; decided by the maintainer.

## Context

Everything was GPL-2.0-or-later, so a program that built on the library had to be GPL too. Zig compiles a library into the program, so the plain LGPL would ask such a program to be relinkable.

## Decision

The library is `LGPL-2.1-or-later WITH Simple-Library-Usage-exception`; the programs stay GPL-2.0-or-later. The exception was first `OCaml-LGPL-linking-exception`; on 2026-12-08 the maintainer chose the one their other libraries use, which asks a program to give notice that it uses the library. `LICENSE` says which files are which, and `testdata/check.sh` checks their headers. A new file under `src/` outside `src/commands/` gets the LGPL line, and must not copy GPL code from elsewhere.

All commits were by the maintainer. A search of the library's comments found no code taken from GPL sources of others; image decoding safeguards follow dkde, the maintainer's own.

## Consequences

The aim is met only when everything the library links allows it: util-core is GPL in the release pinned today. Move to its relicensed release when there is one. Programs linking a library with this exception must give notice of it. Code moved from `src/commands/` into the library needs its header changed.
