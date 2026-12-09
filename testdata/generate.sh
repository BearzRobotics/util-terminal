#!/bin/sh
# Rebuilds every file in this directory from code. Needs ffmpeg,
# ImageMagick (`magick`), and Ghostscript (`gs`). Nothing here is downloaded or taken from anywhere:
# the pictures are ffmpeg test patterns and drawn shapes, the sounds are
# generated tones, so the files carry the project's own licence.
set -eu
cd "$(dirname "$0")"
rm -rf image audio video document broken
mkdir image audio video document broken

# ---- images: a 64x48 test pattern in each format ----
ffmpeg -v error -f lavfi -i testsrc=size=64x48:rate=1 -frames:v 1 -y image/pattern.png
for f in jpg gif bmp tiff tga webp; do
  magick image/pattern.png image/pattern.$f
done
magick image/pattern.png -depth 8 image/pattern.pcx
magick -size 32x32 xc:none -fill '#e03030' -draw 'circle 16,16 16,2' image/alpha.png
magick image/pattern.png -resize 400% -filter point image/big.png   # 256x192
ffmpeg -v error -f lavfi -i testsrc=size=48x32:rate=4 -t 1 -y image/anim.gif

# ---- audio: 1 second tones with tags ----
ffmpeg -v error -f lavfi -i sine=frequency=440:duration=1 -ar 22050 -ac 1 -y audio/tone.wav
ffmpeg -v error -f lavfi -i sine=frequency=440:duration=1 -ar 22050 -ac 1 \
  -metadata title="Test Tone" -metadata artist="util-terminal" -metadata album="Test Files" \
  -metadata track=1 -metadata date=2026 -y audio/tone.flac
ffmpeg -v error -f lavfi -i sine=frequency=440:duration=1 -ar 22050 -ac 1 \
  -metadata title="Test Tone" -metadata artist="util-terminal" -metadata album="Test Files" \
  -y audio/tone.mp3
ffmpeg -v error -f lavfi -i sine=frequency=440:duration=1 -ar 48000 -ac 1 \
  -metadata title="Test Tone" -metadata artist="util-terminal" -y audio/tone.ogg
ffmpeg -v error -f lavfi -i sine=frequency=440:duration=1 -ar 48000 -ac 1 \
  -metadata title="Test Tone" -metadata artist="util-terminal" -y audio/tone.opus

# ---- audio with a cover picture (the test pattern) ----
ffmpeg -v error -i audio/tone.wav -i image/pattern.png -map 0 -map 1 -c:a flac -c:v copy -disposition:v attached_pic \
  -metadata title="With Cover" -y audio/cover.flac
ffmpeg -v error -i audio/tone.wav -i image/pattern.png -map 0 -map 1 -c:a libmp3lame -c:v copy -id3v2_version 3 \
  -metadata:s:v title="Cover" -metadata:s:v comment="Cover (front)" -metadata title="With Cover" -y audio/cover.mp3

# Ogg and Opus keep the picture as a base64 METADATA_BLOCK_PICTURE comment.
pic=$(python3 - <<'PY'
import base64, struct
png = open("image/pattern.png", "rb").read()
mime = b"image/png"
block = struct.pack(">II", 3, len(mime)) + mime + struct.pack(">I", 0) + struct.pack(">IIII", 64, 48, 24, 0) + struct.pack(">I", len(png)) + png
print(base64.b64encode(block).decode())
PY
)
for e in ogg opus; do
  ffmpeg -v error -i audio/tone.$e -c copy -metadata "METADATA_BLOCK_PICTURE=$pic" -y audio/cover.$e
done

# ---- video: 2 seconds, 160x90, with a tone ----
ffmpeg -v error -f lavfi -i testsrc=size=160x90:rate=15 -f lavfi -i sine=frequency=330 \
  -t 2 -c:v libx264 -pix_fmt yuv420p -preset veryslow -crf 30 -c:a aac -b:a 32k \
  -metadata title="Test Pattern" -y video/pattern.mp4
ffmpeg -v error -f lavfi -i testsrc=size=160x90:rate=15 -t 2 -c:v libvpx-vp9 -b:v 100k -y video/pattern.webm

# ---- broken or odd files, for the error paths ----
: > broken/empty.png
head -c 40 image/pattern.png > broken/truncated.png
head -c 1200 audio/tone.flac > broken/truncated.flac
head -c 700 audio/tone.wav > broken/truncated.wav
cp image/pattern.png broken/png-named-jpg.jpg
printf 'this is not a picture\n' > broken/text-named.png
# a PNG whose header claims 60000x60000 pixels (the data is not there)
python3 - <<'PY'
import struct, zlib
def chunk(t, d):
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
open("broken/huge-claim.png", "wb").write(
    b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 60000, 60000, 8, 6, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(b"\0" * 16)) + chunk(b"IEND", b""))
PY
# ---- documents: two pages of our own words, with metadata and bookmarks ----
cat > document/pages.ps <<'PS'
%!PS
<< /PageSize [595 842] >> setpagedevice
[ /Title (Test Document) /Author (util-terminal) /Subject (Test Files) /Keywords (test, terminal) /DOCINFO pdfmark
[ /Page 1 /Title (First page) /OUT pdfmark
[ /Page 2 /Title (Second page) /OUT pdfmark
/Helvetica findfont 18 scalefont setfont
72 760 moveto (The quick brown fox jumps over the lazy dog.) show
72 730 moveto (This is the first page of the test document.) show
showpage
/Helvetica findfont 18 scalefont setfont
72 760 moveto (A second page, with a second fox.) show
72 730 moveto (Numbers: 2026 and 1360 x 768.) show
showpage
PS
gs -q -dBATCH -dNOPAUSE -dSAFER -sDEVICE=pdfwrite -sstdout=%stderr -sOutputFile=- - < document/pages.ps > document/pages.pdf
gs -q -dBATCH -dNOPAUSE -dSAFER -sDEVICE=pdfwrite -sstdout=%stderr -sUserPassword=secret -sOwnerPassword=owner -dEncryptionR=3 -dKeyLength=128 -sOutputFile=- - < document/pages.ps > document/locked.pdf
rm document/pages.ps
head -c 900 document/pages.pdf > broken/truncated.pdf
printf 'this is not a document\n' > broken/text-named.pdf
echo done

# ---- a book: two chapters of our own words, with contents and a picture ----
python3 - <<'PY'
import zipfile
files = {
    "META-INF/container.xml": '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="EPUB/book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>',
    "EPUB/book.opf": '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">urn:util-terminal:test-book</dc:identifier><dc:title>Test Book</dc:title><dc:creator>util-terminal</dc:creator><dc:language>en</dc:language><meta property="dcterms:modified">2026-12-08T00:00:00Z</meta></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="a" href="one.xhtml" media-type="application/xhtml+xml"/><item id="b" href="two.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
}
def page(title, body):
    return f'<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>{title}</title></head><body>{body}</body></html>'
files["EPUB/nav.xhtml"] = page("Contents", '<nav epub:type="toc"><ol><li><a href="one.xhtml">The first chapter</a></li><li><a href="two.xhtml">The second chapter</a></li></ol></nav>')
files["EPUB/one.xhtml"] = page("One", "<h1>The first chapter</h1><p>The quick brown fox jumps over the lazy dog. This paragraph is long enough that it has to be broken into several lines when it is shown on a page or in a narrow terminal window, with <em>some words in italics</em> and <strong>some in bold</strong>.</p><ul><li>A first item.</li><li>A second item.</li></ul>")
files["EPUB/two.xhtml"] = page("Two", "<h1>The second chapter</h1><p>A second chapter, where the fox rests. Hy­phen­at­ed words are found whole.</p><blockquote><p>A quotation, set apart from the rest.</p></blockquote>")
with zipfile.ZipFile("document/book.epub", "w") as z:
    for name, text in [("mimetype", "application/epub+zip"), *files.items()]:
        info = zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_STORED if name == "mimetype" else zipfile.ZIP_DEFLATED
        z.writestr(info, text.encode())
PY
