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
# A refusal is an exit status of the command's own choosing, not a crash.
refuses() { # description, command...
  what=$1; shift
  "$@" >/dev/null 2>&1; rc=$?
  if [ $rc = 0 ] || [ $rc -ge 125 ]; then echo "FAIL $what (status $rc)"; fail=1; fi
}
for f in png jpg gif bmp tiff tga pcx webp; do
  want "image $f" "$($bin/${p}iinfo testdata/image/pattern.$f 2>&1)" "size: +64 x 48"
done
for f in wav flac mp3 ogg opus; do
  want "audio $f" "$($bin/${p}ainfo testdata/audio/tone.$f 2>&1)" "duration: +0:00:01"
done
for f in mp4 webm; do
  want "video $f" "$($bin/${p}vinfo testdata/video/pattern.$f 2>&1)" "160x90"
done
refuses "empty.png accepted" $bin/${p}iinfo testdata/broken/empty.png
refuses "text-named.png accepted" $bin/${p}iinfo testdata/broken/text-named.png
want "content decides format" "$($bin/${p}iinfo testdata/broken/png-named-jpg.jpg 2>&1)" "format: +PNG"
for f in flac mp3 ogg opus; do
  want "cover $f" "$($bin/${p}athumb -i testdata/audio/cover.$f 2>&1)" "size: +64 x 48"
done
refuses "tone.flac has no cover but athumb found one" $bin/${p}athumb -i testdata/audio/tone.flac
want "awave json" "$($bin/${p}awave -j -c 4 testdata/audio/tone.wav 2>&1)" '"duration": 1\.000.*"peaks": \[\[-4095, 4095\]'
want "pdf info" "$($bin/${p}pinfo testdata/document/pages.pdf 2>&1)" "pages: +2$"
want "pdf title" "$($bin/${p}pinfo testdata/document/pages.pdf 2>&1)" "title: +Test Document"
want "pdf search" "$($bin/${p}pgrep fox testdata/document/pages.pdf 2>&1)" "^2:A second page"
want "pdf text" "$($bin/${p}pcat -p2 testdata/document/pages.pdf 2>&1)" "^A second page"
want "pdf password" "$($bin/${p}pgrep --password=secret fox testdata/document/locked.pdf 2>&1)" "^1:The quick"
refuses "locked.pdf opened without a password" $bin/${p}pinfo testdata/document/locked.pdf
want "book info" "$($bin/${p}pinfo testdata/document/book.epub 2>&1)" "title: +Test Book"
want "book search" "$($bin/${p}pgrep Hyphenated testdata/document/book.epub 2>&1)" "^2:A second chapter"
want "book text" "$($bin/${p}pcat -p2 testdata/document/book.epub 2>&1)" "^The second chapter$"
refuses "text-named.pdf accepted" $bin/${p}pinfo testdata/broken/text-named.pdf
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
cp testdata/image/pattern.png "$work/p.png"
$bin/${p}iresize -W 32 "$work/p.png" >/dev/null 2>&1
want "iresize width" "$($bin/${p}iinfo "$work/p-resized.png" 2>&1)" "size: +32 x 24"
$bin/${p}pconvert -r 72 -o "$work/p.pdf" "$work/p.png" testdata/image/pattern.jpg 2>/dev/null
want "pconvert images" "$($bin/${p}pinfo "$work/p.pdf" 2>&1)" "pages: +2$"
$bin/${p}pconvert -t png -d "$work" testdata/document/pages.pdf >/dev/null 2>&1
want "pconvert pages" "$($bin/${p}iinfo "$work/pages-2.png" 2>&1)" "format: +PNG"
refuses "iresize replaced a file without --force" $bin/${p}iresize -W 32 "$work/p.png"
$bin/${p}athumb -o "$work/c.png" testdata/audio/cover.mp3 && cmp -s "$work/c.png" testdata/image/pattern.png || { echo "FAIL extracted cover differs"; fail=1; }
thumb=$(XDG_CACHE_HOME="$work/cache" $bin/${p}ithumb -s normal testdata/image/big.png 2>&1)
want "ithumb size" "$($bin/${p}iinfo "$thumb" 2>&1)" "size: +128 x 96"
want "ithumb in cache" "$thumb" "$work/cache/thumbnails/normal/[0-9a-f]{32}\\.png"
# Outputs are never written through a symbolic link: it is replaced itself.
echo victim > "$work/victim.txt"; ln -s victim.txt "$work/link.png"
$bin/${p}athumb -f -o "$work/link.png" testdata/audio/cover.mp3 >/dev/null 2>&1
want "athumb wrote through a link" "$(cat "$work/victim.txt")" "^victim$"
ln -sf victim.txt "$work/link2.png"
$bin/${p}vthumb -f -o "$work/link2.png" testdata/video/pattern.mp4 >/dev/null 2>&1
want "vthumb wrote through a link" "$(cat "$work/victim.txt")" "^victim$"
want "vthumb made no picture" "$($bin/${p}iinfo "$work/link2.png" 2>&1)" "format: +PNG"
# A result may not replace another input of the same run, even with --force.
mkdir "$work/same"; cp testdata/image/pattern.png "$work/same/x.png"; cp testdata/image/pattern.jpg "$work/same/x.jpg"
before=$(cksum < "$work/same/x.png")
refuses "iconvert replaced another input" $bin/${p}iconvert -f -t png "$work/same/x.jpg" "$work/same/x.png"
$bin/${p}iconvert -f -t png "$work/same/x.jpg" "$work/same/x.png" >/dev/null 2>&1
want "iconvert changed an input" "$(cksum < "$work/same/x.png")" "^${before}$"
cp testdata/image/pattern.png "$work/same/y.png"; cp testdata/image/pattern.png "$work/same/y-resized.png"
before=$(cksum < "$work/same/y-resized.png")
$bin/${p}iresize -f -W 8 "$work/same/y.png" "$work/same/y-resized.png" >/dev/null 2>&1
want "iresize changed an input" "$(cksum < "$work/same/y-resized.png")" "^${before}$"
# Two documents of one name must not replace each other's pages under --force.
mkdir "$work/da" "$work/db" "$work/dl" "$work/pout"
cp testdata/document/pages.pdf "$work/da/doc.pdf"; cp testdata/document/pages.pdf "$work/db/doc.pdf"
refuses "pconvert let a second doc.pdf replace the first one's pages" $bin/${p}pconvert -t png -r 20 -f -d "$work/pout" "$work/da/doc.pdf" "$work/db/doc.pdf"
# pconvert never writes through a link: the link is replaced itself.
cp testdata/document/pages.pdf "$work/dl/s.pdf"; echo victim > "$work/victim2.txt"; ln -s ../victim2.txt "$work/dl/s-1.png"
$bin/${p}pconvert -t png -r 20 -f "$work/dl/s.pdf" >/dev/null 2>&1
want "pconvert wrote through a link" "$(cat "$work/victim2.txt")" "^victim$"
want "unicode inspect" "$($bin/${p}unicode U+2192 2>&1)" "RIGHTWARDS ARROW$"
want "unicode search" "$($bin/${p}unicode euro sign 2>&1)" "^U\+20AC"
want "unicode reads standard input" "$(printf '\033' | $bin/${p}unicode 2>&1)" "U\+001B"
printf '\033' | $bin/${p}unicode 2>&1 | LC_ALL=C grep -q "$(printf '\033')" && { echo "FAIL unicode wrote a control character"; fail=1; }
$bin/${p}clipboard frobnicate >/dev/null 2>&1; [ $? = 2 ] || { echo "FAIL clipboard accepted an unknown action"; fail=1; }
want "hints list" "$(printf 'see \033[1msrc/main.zig:3\033[0m now\n' | $bin/${p}hints -l 2>&1)" "^src/main.zig:3$"
printf 'color1 #ff0000\nbackground #101010\n' > "$work/t.conf"
want "themes export" "$($bin/${p}themes export -f ghostty "$work/t.conf" 2>&1)" "^palette = 1=#ff0000$"
refuses "fonts accepted a file that is no font" $bin/${p}fonts info testdata/broken/text-named.png
want "vconvert command" "$($bin/${p}vconvert -n -o "$work/x.webm" testdata/video/pattern.mp4 2>&1)" "libvpx-vp9.*x\.webm$"
# The library is LGPL, the programs GPL (LICENSE).
for f in $(find src -name '*.zig'); do
  case $f in
    src/commands/*|src/commands.zig|src/exe.zig|src/multicall.zig|src/test_all.zig) pattern='SPDX-License-Identifier: GPL-2.0-or-later' ;;
    *) pattern='SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception' ;;
  esac
  head -1 "$f" | grep -qF "$pattern" || { echo "FAIL $f: wrong or missing licence line"; fail=1; }
done

# Every option a command parses is named in its --help.
for f in src/commands/*/*.zig; do
  name=$(basename "$f" .zig)
  [ -x "$bin/$p$name" ] || continue
  help=$($bin/$p$name --help 2>&1)
  for opt in $(sed -n 's/.*\.{ \.name = "\([a-z0-9-]*\)".*\.id = .*/\1/p' "$f"); do
    printf '%s\n' "$help" | grep -qE -- "--$opt([^a-z0-9-]|$)" || { echo "FAIL $name --help lacks --$opt"; fail=1; }
  done
done

# And the other way: every --option the help shows is one the command parses
# (named in its table), so a deleted option cannot stay in the help.
for f in src/commands/*/*.zig; do
  name=$(basename "$f" .zig)
  [ -x "$bin/$p$name" ] || continue
  parsed=$(sed -n 's/.*\.{ \.name = "\([a-z0-9-]*\)".*\.id = .*/\1/p' "$f")
  for opt in $($bin/$p$name --help 2>&1 | sed -n 's/^ *\(-[A-Za-z0-9],\? *\)\?--\([a-z][a-z0-9-]*\).*/\2/p' | sort -u | grep -vx -e help -e version); do
    printf '%s\n' "$parsed" | grep -qx -- "$opt" || { echo "FAIL $name --help shows --$opt, which its table lacks"; fail=1; }
  done
done

# -h is --help, except in pgrep where -h means --no-filename (grep).
for f in src/commands/*/*.zig; do
  name=$(basename "$f" .zig)
  [ -x "$bin/$p$name" ] || continue
  long=$($bin/$p$name --help 2>/dev/null)
  if [ "$name" = pgrep ]; then
    printf '%s\n' "$long" | grep -q -- '^ *-h, --help' && { echo "FAIL pgrep --help claims -h"; fail=1; }
    continue
  fi
  short=$($bin/$p$name -h 2>/dev/null); rc=$?
  [ $rc = 0 ] && [ -n "$short" ] && [ "$short" = "$long" ] || { echo "FAIL $name -h is not --help (status $rc)"; fail=1; }
  printf '%s\n' "$long" | grep -q -- '^ *-h, --help' || { echo "FAIL $name --help does not show -h"; fail=1; }
done

# Tests run only in files that test_all.zig imports.
for f in $(grep -rl '^test ' src); do
  [ "$f" = src/test_all.zig ] && continue
  grep -qF "@import(\"${f#src/}\")" src/test_all.zig || { echo "FAIL $f has tests that test_all.zig does not import"; fail=1; }
done

for f in huge-claim.png truncated.png; do
  refuses "$f decoded" $bin/${p}iresize -W 8 -f -o "$work/broken.png" testdata/broken/$f
done
for f in truncated.wav truncated.flac; do
  $bin/${p}ainfo testdata/broken/$f >/dev/null 2>&1; [ $? -lt 125 ] || { echo "FAIL $f crashed ainfo"; fail=1; }
done
for tool in pinfo pcat; do
  $bin/$p$tool testdata/broken/truncated.pdf >/dev/null 2>&1; [ $? -lt 125 ] || { echo "FAIL truncated.pdf crashed $tool"; fail=1; }
done
want "animation" "$($bin/${p}iinfo testdata/image/anim.gif 2>&1)" "format: +GIF"
want "alpha" "$($bin/${p}iinfo testdata/image/alpha.png 2>&1)" "format: +PNG"

# A shell trusts a description only if --help holds what it names.
for d in data/structured/*.json; do
  name=$(basename "$d" .json)
  help=$($bin/$p$name --help 2>&1)
  flags=$(sed -n '/"identify"/,/^ *\],*$/ s/^ *"\(--[^"]*\)",*$/\1/p' "$d")
  [ -n "$flags" ] || { echo "FAIL $d names no option to identify it by"; fail=1; }
  for flag in $flags; do
    printf '%s\n' "$help" | grep -qF -- "$flag" || { echo "FAIL $p$name --help lacks $flag"; fail=1; }
  done
done

if [ -z "$p" ]; then testdata/check-structured.sh "$bin" || fail=1; fi

[ $fail = 0 ] && echo "all test files read as expected"
exit $fail
