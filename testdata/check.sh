#!/bin/sh
# Runs the info tools over the test files and checks what they say.
# Usage: testdata/check.sh [BIN_DIR]   (default: zig-out/bin)
cd "$(dirname "$0")/.." || exit 1
bin=${1:-zig-out/bin}
fail=0
want() { # description, command output, pattern
  if printf '%s\n' "$2" | grep -qE "$3"; then :; else echo "FAIL $1"; fail=1; fi
}
for f in png jpg gif bmp tiff tga pcx webp; do
  want "image $f" "$($bin/tiinfo testdata/image/pattern.$f 2>&1)" "size: +64 x 48"
done
for f in wav flac mp3 ogg opus; do
  want "audio $f" "$($bin/tainfo testdata/audio/tone.$f 2>&1)" "duration: +0:00:01"
done
for f in mp4 webm; do
  want "video $f" "$($bin/tvinfo testdata/video/pattern.$f 2>&1)" "160"
done
$bin/tiinfo testdata/broken/empty.png >/dev/null 2>&1 && { echo "FAIL empty.png accepted"; fail=1; }
$bin/tiinfo testdata/broken/text-named.png >/dev/null 2>&1 && { echo "FAIL text-named.png accepted"; fail=1; }
want "content decides format" "$($bin/tiinfo testdata/broken/png-named-jpg.jpg 2>&1)" "format: +PNG"
[ $fail = 0 ] && echo "all test files read as expected"
exit $fail
