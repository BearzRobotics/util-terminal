// SPDX-License-Identifier: GPL-2.0-or-later
//! Multicall entry point. Dispatch order:
//!   1. basename of argv[0] is an enabled command's executable name -> run it;
//!   2. otherwise argv[0] is the multicall binary and argv[1] is the command:
//!      `util-terminal <command> [args...]`.
//! Unknown commands exit 127; a bare invocation or `--help` lists commands.

const std = @import("std");
const options = @import("build_options");
const cli = @import("util_core").cli;
const commands = @import("commands.zig");

const enabled = options.commands;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var ctx: cli.Context = .{
        .name = "",
        .args = args[1..],
        .io = init.io,
        .gpa = init.gpa,
        .environ = init.environ_map,
    };

    const invoked = baseName(args[0]);
    if (commands.findByExe(enabled, options.program_prefix, invoked)) |found| {
        ctx.name = invoked;
        return cli.finish(ctx, found.run(ctx));
    }

    if (args.len < 2 or std.mem.eql(u8, args[1], "--help")) return usage(ctx, args.len >= 2);
    if (std.mem.eql(u8, args[1], "--list")) return list(ctx);
    ctx.name = args[1];
    ctx.args = args[2..];
    if (commands.findByName(enabled, args[1])) |run| return cli.finish(ctx, run(ctx));

    cli.warn(.{ .name = invoked, .args = &.{}, .io = init.io, .gpa = init.gpa }, "unknown command '{s}'", .{args[1]});
    return 127;
}

fn baseName(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| return path[i + 1 ..];
    return path;
}

fn list(ctx: cli.Context) u8 {
    inline for (enabled) |e| {
        if (!cli.writeStdout(ctx.io, e ++ "\n")) return 1;
    }
    return 0;
}

fn usage(ctx: cli.Context, explicit: bool) u8 {
    const text = "Usage: util-terminal <command> [arguments...]\n" ++
        "   or: <executable> [arguments...]  (standalone or linked, e.g. detect)\n\n" ++
        "Use 'util-terminal --list' to list the available commands.\n";
    if (explicit) return if (cli.writeStdout(ctx.io, text)) 0 else 1;
    std.Io.File.stderr().writeStreamingAll(ctx.io, text) catch {};
    return 2;
}
