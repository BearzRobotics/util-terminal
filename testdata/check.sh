#!/bin/sh
# Runs the info tools over the test files and checks what they say.
# Usage: testdata/check.sh [BIN_DIR [PROGRAM_PREFIX]]   (default: zig-out/bin)
cd "$(dirname "$0")/.." || exit 1
bin=${1:-zig-out/bin}
p=${2:-}
fail=0
want() { # description, command output, pattern
  if printf '%s\n' "$2" | grep -qE "$3"; then :; else echo "FAIL $1"; fail=1; fi
}
for f in png jpg gif bmp tiff tga pcx webp; do
  want "image $f" "$($bin/${p}iinfo testdata/image/pattern.$f 2>&1)" "size: +64 x 48"
done
for f in wav flac mp3 ogg opus; do
  want "audio $f" "$($bin/${p}ainfo testdata/audio/tone.$f 2>&1)" "duration: +0:00:01"
done
for f in mp4 webm; do
  want "video $f" "$($bin/${p}vinfo testdata/video/pattern.$f 2>&1)" "160"
done
$bin/${p}iinfo testdata/broken/empty.png >/dev/null 2>&1 && { echo "FAIL empty.png accepted"; fail=1; }
$bin/${p}iinfo testdata/broken/text-named.png >/dev/null 2>&1 && { echo "FAIL text-named.png accepted"; fail=1; }
want "content decides format" "$($bin/${p}iinfo testdata/broken/png-named-jpg.jpg 2>&1)" "format: +PNG"
for f in flac mp3 ogg opus; do
  want "cover $f" "$($bin/${p}athumb -i testdata/audio/cover.$f 2>&1)" "size: +64 x 48"
done
$bin/${p}athumb -i testdata/audio/tone.flac >/dev/null 2>&1 && { echo "FAIL tone.flac has no cover but athumb found one"; fail=1; }
want "awave json" "$($bin/${p}awave -j -c 4 testdata/audio/tone.wav 2>&1)" '"duration": 1\.000.*"peaks": \[\[-4095, 4095\]'
want "pdf info" "$($bin/${p}pinfo testdata/document/pages.pdf 2>&1)" "pages: +2$"
want "pdf title" "$($bin/${p}pinfo testdata/document/pages.pdf 2>&1)" "title: +Test Document"
want "pdf search" "$($bin/${p}pgrep fox testdata/document/pages.pdf 2>&1)" "^2:A second page"
want "pdf text" "$($bin/${p}pcat -p2 testdata/document/pages.pdf 2>&1)" "^A second page"
want "pdf password" "$($bin/${p}pgrep --password=secret fox testdata/document/locked.pdf 2>&1)" "^1:The quick"
$bin/${p}pinfo testdata/document/locked.pdf >/dev/null 2>&1 && { echo "FAIL locked.pdf opened without a password"; fail=1; }
want "book info" "$($bin/${p}pinfo testdata/document/book.epub 2>&1)" "title: +Test Book"
want "book search" "$($bin/${p}pgrep Hyphenated testdata/document/book.epub 2>&1)" "^2:A second chapter"
want "book text" "$($bin/${p}pcat -p2 testdata/document/book.epub 2>&1)" "^The second chapter$"
$bin/${p}pinfo testdata/broken/text-named.pdf >/dev/null 2>&1 && { echo "FAIL text-named.pdf accepted"; fail=1; }
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
cp testdata/image/pattern.png "$work/p.png"
$bin/${p}iresize -W 32 "$work/p.png" >/dev/null 2>&1
want "iresize width" "$($bin/${p}iinfo "$work/p-resized.png" 2>&1)" "size: +32 x 24"
$bin/${p}pconvert -r 72 -o "$work/p.pdf" "$work/p.png" testdata/image/pattern.jpg 2>/dev/null
want "pconvert images" "$($bin/${p}pinfo "$work/p.pdf" 2>&1)" "pages: +2$"
$bin/${p}pconvert -t png -d "$work" testdata/document/pages.pdf >/dev/null 2>&1
want "pconvert pages" "$($bin/${p}iinfo "$work/pages-2.png" 2>&1)" "format: +PNG"
$bin/${p}iresize -W 32 "$work/p.png" >/dev/null 2>&1 && { echo "FAIL iresize replaced a file without --force"; fail=1; }
$bin/${p}athumb -o "$work/c.png" testdata/audio/cover.mp3 && cmp -s "$work/c.png" testdata/image/pattern.png || { echo "FAIL extracted cover differs"; fail=1; }
thumb=$(XDG_CACHE_HOME="$work/cache" $bin/${p}ithumb -s normal testdata/image/big.png 2>&1)
want "ithumb size" "$($bin/${p}iinfo "$thumb" 2>&1)" "size: +128 x 96"
want "ithumb in cache" "$thumb" "$work/cache/thumbnails/normal/[0-9a-f]{32}\\.png"
want "unicode inspect" "$($bin/${p}unicode U+2192 2>&1)" "RIGHTWARDS ARROW$"
want "unicode search" "$($bin/${p}unicode euro sign 2>&1)" "^U\+20AC"
printf '\033' | $bin/${p}unicode 2>&1 | LC_ALL=C grep -q "$(printf '\033')" && { echo "FAIL unicode wrote a control character"; fail=1; }
$bin/${p}clipboard frobnicate >/dev/null 2>&1; [ $? = 2 ] || { echo "FAIL clipboard accepted an unknown action"; fail=1; }
want "hints list" "$(printf 'see \033[1msrc/main.zig:3\033[0m now\n' | $bin/${p}hints -l 2>&1)" "^src/main.zig:3$"
printf 'color1 #ff0000\nbackground #101010\n' > "$work/t.conf"
want "themes export" "$($bin/${p}themes export -f ghostty "$work/t.conf" 2>&1)" "^palette = 1=#ff0000$"
$bin/${p}fonts info testdata/broken/text-named.png >/dev/null 2>&1 && { echo "FAIL fonts accepted a file that is no font"; fail=1; }
want "vconvert command" "$($bin/${p}vconvert -n -o "$work/x.webm" testdata/video/pattern.mp4 2>&1)" "libvpx-vp9.*x\.webm$"
# The library is LGPL, the programs GPL (LICENSE).
for f in $(find src -name '*.zig'); do
  case $f in
    src/commands/*|src/commands.zig|src/exe.zig|src/multicall.zig|src/test_all.zig) pattern='SPDX-License-Identifier: GPL-2.0-or-later' ;;
    *) pattern='SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception' ;;
  esac
  head -1 "$f" | grep -qF "$pattern" || { echo "FAIL $f: wrong or missing licence line"; fail=1; }
done

# Tests run only in files that test_all.zig imports.
for f in $(grep -rl '^test ' src); do
  [ "$f" = src/test_all.zig ] && continue
  grep -qF "@import(\"${f#src/}\")" src/test_all.zig || { echo "FAIL $f has tests that test_all.zig does not import"; fail=1; }
done

# A shell trusts a description only if --help holds what it names.
for d in data/structured/*.json; do
  name=$(basename "$d" .json)
  help=$($bin/$p$name --help 2>&1)
  for flag in $(sed -n '/"identify"/,/]/ s/^ *"\(--[^"]*\)",*$/\1/p' "$d"); do
    printf '%s\n' "$help" | grep -qF -- "$flag" || { echo "FAIL $p$name --help lacks $flag"; fail=1; }
  done
done

if [ -z "$p" ]; then testdata/check-structured.sh "$bin" || fail=1; fi

[ $fail = 0 ] && echo "all test files read as expected"
exit $fail
