# Unicode character names

`names.tsv.gz` is made by `generate.py` from the Unicode Character Database 16.0.0 (`UnicodeData.txt`, `NameAliases.txt`, `Blocks.txt`, as shipped in Debian's `unicode-data` package). The data is under the Unicode License V3; `LICENSE` is that package's copyright file.

Regenerate: `python3 -I generate.py /usr/share/unicode names.tsv.gz`
