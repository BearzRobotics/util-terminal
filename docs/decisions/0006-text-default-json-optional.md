# 0006: Text by default, JSON optional

Status: accepted (maintainer, 2026-12-05)

Context: the maintainer's shell, dksh, has both `|` (text) and `|>` (JSON). Other modern tools also exchange JSON.

Decision: data-reporting commands print Unix text by default and take `--json`/`-j` for JSON output; filters may read JSON through an explicit option. Fields shared by several commands come from one library writer. Written into ai/SPEC.md §5.5.

Consequences: `detect`, `iinfo` and `igrep` have `--json`; `test` still needs one. A JSON-input mode for `igrep` (reading `iinfo --json` output) is planned. JSON field names stay experimental until a first release.
