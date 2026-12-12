# Handoff (2026-12-12)

State of util-terminal after the audit fixes and the 0.1.0-rc.6 release.

## Where things stand

- Released: **v0.1.0-rc.6** (pre-release) on GitHub, tarball with `zig-pkg` for offline builds. sha256 `576091c279a0263275ffc4e2cde1acb855367e973b2f427178a0a2b0175b561e`.
- **v0.1.0-rc.5** has a tag but no GitHub release (only tagged). rc.6's notes point to the changelog entries of both.
- Dependencies: pdf-zig 0.14.0, pdfrender-zig 0.3.0-rc.9, ebook-zig 0.1.0-rc.9, util-core 0.6.0, kitty-zig 0.2.0. pdfrender pins the ebook release, so pdfrender-zig moves first, then ebook-zig and pdf-zig follow it.
- `master` is pushed and clean. 377 unit tests pass; `testdata/check.sh` is clean on a full build and on the offline tarball build.
- **dkbuild has not been told** about rc.6 (no dkbuild session was running). Message to send: the release URL, the sha256 above, the pinned dependencies, and that the tarball includes `zig-pkg`.

## What was done since rc.4

The bug hunt of 2026-12-11 (reports in `docs/bugs/`, git-ignored; fixed ones are in `docs/bugs/fixed/`). Fixed in rc.5/rc.6, by area:

- Converters refuse to replace an input or an earlier result of the same run (`job.Claims`, `convert_job.zig`); `pconvert` writes beside and renames; a missing output folder is named.
- `pview`: notes (locked when a line cannot be kept whole, mode and links kept, rename no longer overwrites), failed open keeps path and password, long notes wrap and scroll, EPUB text read once per chapter (`book_pages.Page.Reader`), dialog fixes.
- Images, terminal tools, files, audio and video: see `CHANGELOG.md` (rc.5 and rc.6).
- Weak tests strengthened (610-615, 650-657); `check.sh` now reads whole "identify" lists, runs the truncated samples through their own tools, and checks that every `--option` shown in `--help` is in the command's table.
- 953: `pview` and `fm` send pictures padded to whole cells with their corner colour (`raster.padToCells`).

## Still open

- **950**: `test visual` can fail the crop question on terminals that smooth enlarged small pictures (Ghostty), because the check image is 2x2. Needs a larger check image with big solid blocks and reworked questions. `docs/bugs/950-*.md`.
- Nothing else from the audit is open. New bugs found later go in `docs/bugs/` with the same format.

## How to build, test, release

- The machine is often heavily loaded; a full build plus `check.sh` can take 10-20 minutes. Run long jobs in the background and wait with a Monitor until-loop.
- Unit tests: `zig build test --summary all`. Binaries: `zig build -p <scratch dir>`, then `sh testdata/check.sh <dir>/bin`. Do not install into `zig-out/bin` while other sessions use it.
- Release recipe (as done for rc.4 and rc.6):
  1. Bump the version in `build.zig.zon` and `src/root.zig`; write the `CHANGELOG.md` entry; commit; push.
  2. `git tag -a vX -m X`; `W=$HOME/.cache/util-terminal-build/relN` (the NVMe drive, `/stuff` is slow); `git archive vX | tar x -C $W/util-terminal-X`; in it run `zig build --fetch=all --cache-dir $W/fc` so `zig-pkg` is filled; `tar czf` it.
  3. Offline check: extract, `zig build --system zig-pkg -Doptimize=ReleaseSafe` with `ZIG_GLOBAL_CACHE_DIR=$W/gc`, run `check.sh` and `--version`.
  4. `git push origin vX`; `gh release create vX <tarball> --prerelease --title ... --notes ...`; compare the sha256 of the downloaded asset with the local file.

## Rules to keep (also in the memory notes)

- Do not edit the libraries (zig-pkg, pdf-zig, pdfrender-zig, ebook-zig, util-core, kitty-zig); bugs in them go to their own sessions, and this project takes their releases.
- Commands print Unix text by default; `--json` is opt-in; `--json-in` where input is useful (dksh pipelines).
- Names printed by tools are always cleaned of control characters, even when piped.
- Commit messages end with the `Co-Authored-By` line; commit verified work without asking about each step.
- Do not stop programs another session started (`dkbuild pkg ...`, `chain.sh`, dkconsole builds).
