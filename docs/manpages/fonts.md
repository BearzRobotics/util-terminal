# NAME

fonts - list installed fonts, describe one and show how it looks

# SYNOPSIS

    fonts [OPTION]... [list [WORD]...]

    fonts [OPTION]... info FONT...

    fonts [OPTION]... show FONT [TEXT]...

    fonts -h | --help | --version

As part of the multicall binary: `util-terminal fonts ...`. The standalone executable is `fonts`, or with a build prefix such as `-Dprogram-prefix=t`, `tfonts`.

# DESCRIPTION

**fonts** reads TrueType and OpenType files (`.ttf`, `.otf`, `.ttc`, `.otc`) itself; fontconfig is not used.

**list** (the default) writes the installed fonts whose family or style holds every WORD. **info** gives a font's names, version, copyright and licence, outline kind, glyph count, weight, and the characters it has by Unicode block. **show** draws a sample, or each TEXT as one line, black on white.

A FONT is a file, or else words of a family and style: of the installed fonts holding them all, the plainest is taken (upright, nearest normal weight).

# OPTIONS

-m, --mono
: list: only monospaced fonts.

-c, --char=CHAR
: list: only fonts that have this character, given as itself or as `U+XXXX`. Repeat to ask for several.

-d, --dir=DIR
: Look in DIR (and below) instead of the usual places; may be repeated.

-j, --json[=lines]
: list and info: one JSON object per line, with the full texts and the ranges of characters. With `=lines`, one object a line and no array (`=array` is the default).

-s, --size=PX
: show: pixels to the em (8-300, default 32).

-o, --output=FILE
: show: write a PNG file instead of drawing in the terminal.

-f, --force
: With **-o**, replace an existing file.

-p, --protocol=NAME
: show: `auto` (default), `kitty`, `iterm2`, `sixel` or `ansi` (characters).

-t, --timeout=MS
: Longest silence to wait for the terminal while detecting it (1-60000, default 500).

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

**list** writes family, style and file, separated by tabs, ordered by family and weight.

# FILES

`$XDG_DATA_HOME/fonts` (else `~/.local/share/fonts`), `~/.fonts`, `/usr/local/share/fonts`, `/usr/share/fonts`

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Done. |
| 1 | Nothing found, or a font could not be read or drawn. |
| 2 | Invalid usage. |
| 4 | Terminal or output error. |
| 5 | The terminal lacks the protocol asked for. |

# EXAMPLES

    fonts list --mono

    fonts list -c U+2500 -c λ

    fonts show "dejavu sans mono" "if (a != b) { return -> 0; }"

# SECURITY CONSIDERATIONS

Font files are untrusted. Every read is bounds-checked, and control and direction-override characters in a font's names are shown as `?`.

# LIMITATIONS

- **show** draws TrueType and CFF (`.otf`) outlines. CFF2 variable fonts and bitmap-only fonts cannot be drawn, and of a collection (`.ttc`, `.otc`) the first font is drawn. No kerning or shaping.
- Only the first font of a collection can be drawn.
- Samples are set without kerning or shaping, so scripts that need it do not look as they should.
- WOFF and bitmap fonts are not read.

# SEE ALSO

unicode(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
