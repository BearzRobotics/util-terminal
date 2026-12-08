# 0013: Plain program names by default, a prefix on request

Date: 2026-12-07. Status: accepted; asked for by the maintainer. Replaces decision 0001.

## Context

Decision 0001 gave every standalone executable a `t` prefix to avoid clashes.

## Decision

Standalone executables, their manual pages and descriptions use the command's own name. `-Dprogram-prefix=P` puts P before them, as autoconf's `--program-prefix` does; `t` gives the old names. The multicall binary answers to a link with either name. The short stub pages for the `t` names were removed.

## Consequences

Without a prefix, `test`, `pgrep`, `aplay` and others shadow system programs if their directory comes first in `PATH`, and scripts that expect the system's would break. The README says so. Packagers should set a prefix.
