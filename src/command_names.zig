// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Command names as plain data, so build.zig can read them without importing
//! any command code (and therefore without needing util_core).
//!
//! `name` is the multicall subcommand (`util-terminal detect`); `exe` is the
//! standalone executable. Terminal utilities carry the category prefix `t`
//! (ai/SPEC.md §5) when built on their own, because names such as `test`
//! would otherwise collide with unrelated programs.

pub const Entry = struct { name: []const u8, exe: []const u8 };

pub const entries = [_]Entry{
    .{ .name = "icat", .exe = "ticat" },
    .{ .name = "iinfo", .exe = "tiinfo" },
    .{ .name = "igrep", .exe = "tigrep" },
    .{ .name = "iview", .exe = "tiview" },
    .{ .name = "ithumb", .exe = "tithumb" },
    .{ .name = "iresize", .exe = "tiresize" },
    .{ .name = "iconvert", .exe = "ticonvert" },
    .{ .name = "fm", .exe = "tfm" },
    .{ .name = "aplay", .exe = "taplay" },
    .{ .name = "ainfo", .exe = "tainfo" },
    .{ .name = "agrep", .exe = "tagrep" },
    .{ .name = "athumb", .exe = "tathumb" },
    .{ .name = "aconvert", .exe = "taconvert" },
    .{ .name = "awave", .exe = "tawave" },
    .{ .name = "aview", .exe = "taview" },
    .{ .name = "vinfo", .exe = "tvinfo" },
    .{ .name = "vplay", .exe = "tvplay" },
    .{ .name = "vview", .exe = "tvview" },
    .{ .name = "vthumb", .exe = "tvthumb" },
    .{ .name = "vgrep", .exe = "tvgrep" },
    .{ .name = "vconvert", .exe = "tvconvert" },
    .{ .name = "pinfo", .exe = "tpinfo" },
    .{ .name = "pgrep", .exe = "tpgrep" },
    .{ .name = "pview", .exe = "tpview" },
    .{ .name = "pcat", .exe = "tpcat" },
    .{ .name = "pconvert", .exe = "tpconvert" },
    .{ .name = "unicode", .exe = "tunicode" },
    .{ .name = "clipboard", .exe = "tclipboard" },
    .{ .name = "hints", .exe = "thints" },
    .{ .name = "themes", .exe = "tthemes" },
    .{ .name = "fonts", .exe = "tfonts" },
    .{ .name = "detect", .exe = "tdetect" },
    .{ .name = "test", .exe = "ttest" },
};

/// Every command name, in registry order.
pub const all = blk: {
    var names: [entries.len][]const u8 = undefined;
    for (entries, 0..) |e, i| names[i] = e.name;
    break :blk names;
};

/// Standalone executable name for command `name`; `name` itself if unknown.
pub fn exeName(name: []const u8) []const u8 {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e.exe;
    return name;
}

const std = @import("std");
