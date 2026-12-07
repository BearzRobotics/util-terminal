#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Make names.tsv.gz from the Unicode Character Database.

usage: generate.py UCD-DIRECTORY OUTPUT   (Debian: /usr/share/unicode)

Lines are tab separated: "B first last name" for a block; "R first last
category prefix" for a range whose names are made from the code point;
"C code category name aliases" for a character (aliases joined by ";").
"""
import gzip, os, sys

ucd, output = sys.argv[1], sys.argv[2]
def rows(name):
    with open(os.path.join(ucd, name), encoding="utf-8") as f:
        for line in f:
            line = line.split("#")[0].strip()
            if line:
                yield [x.strip() for x in line.split(";")]

aliases = {}
for code, alias, _kind in rows("NameAliases.txt"):
    aliases.setdefault(int(code, 16), []).append(alias)

out = []
for span, name in rows("Blocks.txt"):
    first, last = span.split("..")
    out.append(f"B\t{first}\t{last}\t{name}")

first = None
for r in rows("UnicodeData.txt"):
    code, name, category, old = int(r[0], 16), r[1], r[2], r[10]
    if name.endswith(", First>"):
        first = (code, name[1:-8])
        continue
    if name.endswith(", Last>"):
        start, label = first
        prefix = ("HANGUL" if label == "Hangul Syllable" else
                  "CJK UNIFIED IDEOGRAPH-" if label.startswith("CJK Ideograph") else
                  "TANGUT IDEOGRAPH-" if label.startswith("Tangut Ideograph") else "")
        out.append(f"R\t{start:04X}\t{code:04X}\t{category}\t{prefix}")
        continue
    known = list(aliases.get(code, []))
    if name == "<control>":
        name = known.pop(0) if known else ""
    if old and old != name and old not in known:
        known.append(old)
    out.append(f"C\t{code:04X}\t{category}\t{name}\t{';'.join(known)}")

data = ("\n".join(out) + "\n").encode("ascii")
with open(output, "wb") as f:
    f.write(gzip.compress(data, 9, mtime=0))
print(f"{len(out)} lines, {len(data)} bytes")
