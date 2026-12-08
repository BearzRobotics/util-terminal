# 0014: the Kitty graphics protocol comes from kitty-zig

Date: 2026-12-08. Status: accepted; decided by the maintainer.

## Context

The protocol code started here and was copied out to kitty-zig, which dksh also uses. It then gained the rest of the protocol. Two copies would drift.

## Decision

Depend on a tagged release of kitty-zig and delete our copy: the graphics commands, the escape constants, the reply scanner and the tmux passthrough. The names the library exports (`escape`, `reply`, `kitty_graphics`, `passthrough`) stay, now pointing at kitty-zig.

## Consequences

Protocol faults are fixed there, and reach us with a new release. Its tests run there, not in `zig build test` here. Its exception asks for notice that it is used: `NOTICE`, installed in `share/doc/util-terminal/`.
