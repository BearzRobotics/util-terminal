// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Command names as plain data, so build.zig can read them without importing
//! any command code (and therefore without needing util_core).
//!
//! A command has the same name as a multicall subcommand (`util-terminal
//! detect`) and as an executable (`detect`), unless it is built with
//! -Dprogram-prefix (docs/decisions/0013-program-names.md).

pub const all = [_][]const u8{
    "icat",      "iinfo", "igrep",    "iview",    "ithumb", "iresize", "iconvert", "fm",       "aplay",
    "ainfo",     "agrep", "athumb",   "aconvert", "awave",  "aview",   "vinfo",    "vplay",    "vview",
    "vthumb",    "vgrep", "vconvert", "pinfo",    "pgrep",  "pview",   "pcat",     "pconvert", "unicode",
    "clipboard", "hints", "themes",   "fonts",    "detect", "test",
};
