# NAME

themes - browse, preview and try terminal colour themes

# SYNOPSIS

    themes [OPTION]... [browse]

    themes [OPTION]... list [WORD]...

    themes [OPTION]... show | apply | export THEME...

    themes reset

As part of the multicall binary: `util-terminal themes ...`. The standalone executable is `themes`, or with a build prefix such as `-Dprogram-prefix=t`, `tthemes`.

# DESCRIPTION

A THEME is a name from the list, or a file in the form of Ghostty (`palette = 1=#ff0000`), Kitty (`color1 #ff0000`) or Xresources (`*.color1: #ff0000`). The 16 numbered colours, foreground, background, cursor and selection are read; other lines are passed over.

**browse** (the default) shows the themes with a preview of the selected one. **list** writes the names that hold every WORD. **show** writes previews. **apply** gives the terminal the theme's colours until **reset**, or until it is closed; no configuration file is changed. **export** writes the theme in another form, to put in your terminal's configuration. **reset** returns to the configured colours.

# OPTIONS

-d, --dir=DIR
: Also look in DIR, before the usual places; may be repeated.

-D, --dark
: browse and list: only themes with a dark background.

-L, --light
: Only themes with a light background.

-f, --format=NAME
: export: `ghostty` (default), `kitty` or `xresources`.

-h, --help, --version
: Print help or version to standard output and exit 0.

# KEYS

| Key | Action |
|---|---|
| j, k, arrows, PgUp, PgDn, g, G | move |
| / | filter by words in the name (Enter keeps it) |
| a | give the terminal this theme |
| r | reset the terminal's colours |
| Enter | write the name to standard output and quit |
| Esc | remove the filter; again, quit |
| q, Ctrl-C | quit |

A theme applied while browsing stays after quitting.

# FILES

Themes are looked for in these directories; where two have one name, the first wins.

- `$XDG_CONFIG_HOME` (else `~/.config`) under `util-terminal/themes`, `ghostty/themes` and `kitty/themes`
- `$GHOSTTY_RESOURCES_DIR/themes`
- `/usr/local/share/ghostty/themes`, `/usr/share/ghostty/themes`

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Done. |
| 1 | No such theme, none found, or none chosen. |
| 2 | Invalid usage. |
| 4 | Terminal or output error. |

# EXAMPLES

    themes --dark

    themes apply Dracula

    themes export -f kitty "Gruvbox Dark" > ~/.config/kitty/current-theme.conf

# SECURITY CONSIDERATIONS

Only colour values read from a theme are sent to the terminal or written out, never its text. Control characters in file names are shown as `?`.

# LIMITATIONS

- The package holds no themes of its own.
- Terminals differ in which colours may be set; inside tmux, **apply** needs `allow-passthrough on`.
- Without 24-bit colour, previews use the nearest of 256 colours.
- The preview is left out of **browse** in a terminal narrower than 81 columns.

# SEE ALSO

detect(1), util-terminal(1)

# AVAILABILITY

Source code: https://github.com/BearzRobotics/util-terminal
