# 0011: JSON records between programs

Date: 2026-12-07. Status: accepted.

## Context

dksh pipes records between programs (`|>`). util-core and util-unix agreed rules for `--json` and `--json-in`; util-terminal had `--json` with the file under `file`, and `--from-json` with another meaning.

## Decision

Follow the shared rules (util-unix decision 0007, util-core's `jsonin`), as util-terminal(1) states them under JSON RECORDS. `src/pipeline.zig` holds the reading and framing for every command.

- `path` was added beside `file`; no key was removed or given a new meaning.
- `--from-json` stays: it reuses the information in records without reading files.
- `-j` stays as the short form, since these are not GNU commands.
- Times were strings in `pinfo`; `created_epoch` and `modified_epoch` were added.
- Description files are in `data/structured/`, named for the installed `t` programs.

## Alternatives

Detecting JSON on standard input was rejected: only the option makes a command read it.

## Consequences

`fonts list --json` now writes an array, not lines. `--json-in` is not offered by `hints`, `clipboard`, `fonts` or `fm`, whose operands are not lists of files to process. `unicode` and `awave` keep their own shapes. When util-core releases `jsonin`, `pipeline.parse` can be replaced by it.
