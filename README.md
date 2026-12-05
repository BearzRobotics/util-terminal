# util-terminal

Library-first terminal utilities and protocol implementations in Zig. See `ai/SPEC.md` for the specification and `ai/AGENTS.md` for engineering standards.

Status: Phase 1 (foundation). Working: protocol reply scanner, capability model, capability probe, `detect`, `icat`, `iinfo`, `test` (Kitty graphics and keyboard checks).

    zig build                 # util-terminal + tdetect in zig-out/bin
    zig build test
    zig-out/bin/util-terminal detect
