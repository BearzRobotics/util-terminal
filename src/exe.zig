// SPDX-License-Identifier: GPL-2.0-or-later
//! Individual-executable entry point: one binary per command, fixed at build
//! time through `build_options.command`.

const std = @import("std");
const options = @import("build_options");
const cli = @import("util_core").cli;
const commands = @import("commands.zig");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const ctx: cli.Context = .{
        // Diagnostics name the program as built.
        .name = options.program_prefix ++ options.command,
        .args = args[1..],
        .io = init.io,
        .gpa = init.gpa,
        .environ = init.environ_map,
    };
    @import("root.zig").media.image.decode.external_io = init.io;
    return cli.finish(ctx, commands.get(options.command)(ctx));
}
