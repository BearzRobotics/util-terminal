# Keyboard and input-mode checks

`ttest keyboard` (2026-12-05): push/pop of Kitty keyboard flags, and set/reset of modes 2004 and 1004 read back with DECRQM.

| Terminal | kitty keyboard push/pop | bracketed paste | focus events |
|---|---|---|---|
| Kitty 0.45.0 | PASS | PASS | PASS |
| Ghostty | PASS | PASS | PASS |
| XTerm | NONE (no reply) | PASS | PASS |

Not yet run on the other terminals listed in `detection.md`, nor in a multiplexer. Whether key events then arrive in the requested encoding is not checked (needs a person to press keys).
