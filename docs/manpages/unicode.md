# NAME

unicode - search Unicode characters by name and say what characters are

# SYNOPSIS

    unicode [OPTION]... [QUERY]...

    unicode --blocks | --block=NAME

    unicode -h | --help | --version

As part of the multicall binary: `util-terminal unicode [OPTIONS] ...`. The standalone executable is `unicode`, or with a build prefix such as `-Dprogram-prefix=t`, `tunicode`.

# DESCRIPTION

Each QUERY is taken as one of:

- `U+XXXX`, or a range `U+XXXX..U+YYYY` (also with `-` between): those code points;
- a single character, or anything holding a byte outside ASCII or a control: text, inspected character by character;
- otherwise a word to search for.

The search words of one run are taken together: a character is listed when each word begins a word of its name or of another of its names. Case is ignored. `arrow` finds RIGHTWARDS ARROW but not NARROW. Names made from the code point (CJK and Tangut ideographs, Hangul syllables) are not searched.

With no QUERY, the characters of standard input are inspected (at most 1 MiB).

The data is Unicode 16.0, built into the program.

# OPTIONS

-c, --characters
: Take every QUERY as text.

-s, --search
: Take every QUERY as a search word, even a single letter.

-l, --long
: Add the general category, the UTF-8 bytes, the block and other names.

-b, --block=NAME
: List the characters of the block NAME.

--blocks
: List the blocks.

-j, --json
: One JSON object per line: `code`, `character`, `name`, `category`, `utf8`, `block`, `aliases`.

-h, --help, --version
: Print help or version to standard output and exit 0.

# OUTPUT

One line per character: code point, character and name, separated by tabs; with **--long** then category, UTF-8 bytes, block and other names (separated by `;`). Combining marks are shown on a dotted circle (U+25CC).

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Something was listed. |
| 1 | Nothing matched. |
| 2 | Invalid usage. |
| 4 | Input or output error. |

# EXAMPLES

    unicode rightwards arrow

    printf 'naïve' | unicode --long

    unicode U+2500..U+257F

# SECURITY CONSIDERATIONS

The character field is left empty for controls, format characters (including the direction overrides), line and paragraph separators, surrogates and unassigned code points, so inspecting hostile text does not let it act on the terminal.

# SEE ALSO

util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
