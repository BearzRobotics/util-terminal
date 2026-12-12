// SPDX-License-Identifier: GPL-2.0-or-later
//! Command registry. Each command lives in src/commands/<category>/<name>.zig
//! and exports `pub fn main(ctx: util_core.cli.Context) u8`.
//!
//! To add a command: create its file, add it to `command_names.all` and to
//! `modules` below.

const std = @import("std");
const cli = @import("util_core").cli;
const names = @import("command_names.zig");

pub const all = names.all;

/// Command source files keyed by command name (@import needs a literal).
pub const modules = .{
    .icat = @import("commands/image/icat.zig"),
    .iinfo = @import("commands/image/iinfo.zig"),
    .igrep = @import("commands/image/igrep.zig"),
    .iview = @import("commands/image/iview.zig"),
    .ithumb = @import("commands/image/ithumb.zig"),
    .iresize = @import("commands/image/iresize.zig"),
    .iconvert = @import("commands/image/iconvert.zig"),
    .fm = @import("commands/files/fm.zig"),
    .aplay = @import("commands/audio/aplay.zig"),
    .ainfo = @import("commands/audio/ainfo.zig"),
    .agrep = @import("commands/audio/agrep.zig"),
    .athumb = @import("commands/audio/athumb.zig"),
    .aconvert = @import("commands/audio/aconvert.zig"),
    .awave = @import("commands/audio/awave.zig"),
    .aview = @import("commands/audio/aview.zig"),
    .vinfo = @import("commands/video/vinfo.zig"),
    .vplay = @import("commands/video/vplay.zig"),
    .vview = @import("commands/video/vview.zig"),
    .vthumb = @import("commands/video/vthumb.zig"),
    .vconvert = @import("commands/video/vconvert.zig"),
    .vgrep = @import("commands/video/vgrep.zig"),
    .pinfo = @import("commands/document/pinfo.zig"),
    .pgrep = @import("commands/document/pgrep.zig"),
    .pview = @import("commands/document/pview.zig"),
    .pcat = @import("commands/document/pcat.zig"),
    .pconvert = @import("commands/document/pconvert.zig"),
    .unicode = @import("commands/terminal/unicode.zig"),
    .clipboard = @import("commands/terminal/clipboard.zig"),
    .hints = @import("commands/terminal/hints.zig"),
    .themes = @import("commands/terminal/themes.zig"),
    .fonts = @import("commands/terminal/fonts.zig"),
    .detect = @import("commands/terminal/detect.zig"),
    .@"test" = @import("commands/terminal/test.zig"),
};

/// The frontend for command `name` (known when the program is built, so that
/// only the commands that were asked for are compiled in).
pub fn get(comptime name: []const u8) cli.CommandFn {
    return &@field(modules, name).main;
}

/// Multicall subcommand lookup: `util-terminal detect`.
pub fn findByName(comptime enabled: []const []const u8, name: []const u8) ?cli.CommandFn {
    inline for (enabled) |e| if (std.mem.eql(u8, e, name)) return get(e);
    return null;
}

/// Lookup by the name the program was invoked as: a link named for a command,
/// with or without the build's prefix.
pub fn findByExe(comptime enabled: []const []const u8, prefix: []const u8, exe: []const u8) ?struct { name: []const u8, run: cli.CommandFn } {
    inline for (enabled) |e| {
        const prefixed = exe.len == prefix.len + e.len and std.mem.startsWith(u8, exe, prefix) and std.mem.endsWith(u8, exe, e);
        if (prefixed or std.mem.eql(u8, exe, e)) return .{ .name = e, .run = get(e) };
    }
    return null;
}

test "a link may carry the prefix or not" {
    const t = std.testing;
    const enabled = comptime [_][]const u8{ "icat", "test" };
    try t.expectEqualStrings("icat", findByExe(&enabled, "t", "ticat").?.name);
    try t.expectEqualStrings("test", findByExe(&enabled, "t", "test").?.name);
    try t.expectEqualStrings("test", findByExe(&enabled, "t", "ttest").?.name);
    try t.expectEqualStrings("icat", findByExe(&enabled, "", "icat").?.name);
    try t.expect(findByExe(&enabled, "", "ticat") == null);
    try t.expect(findByExe(&enabled, "t", "xicat") == null);
}
