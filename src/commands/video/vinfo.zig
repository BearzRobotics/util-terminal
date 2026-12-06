// SPDX-License-Identifier: GPL-2.0-or-later
//! vinfo: display video and audio file metadata. Thin frontend over
//! `media/video/probe.zig`, which runs ffprobe.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const probe = root.media.video.probe;

const help_text =
    \\Usage: vinfo [OPTION]... FILE...
    \\Display the container, duration, streams, chapters and tags of video and
    \\audio files, as read by ffprobe (part of FFmpeg), which must be installed.
    \\
    \\  -j, --json          write a JSON array with one object per file
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 success; 1 a file could not be read as media; 2 usage
    \\error; 3 ffprobe is not installed; 4 output error.
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var as_json = false;
    var p = getopt.Parser.init(ctx, "j", &.{
        .{ .name = "json", .id = 'j' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "vinfo (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'j' => as_json = true,
            else => unreachable,
        },
    };
    const files = p.operands.items;
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    if (as_json) w.writeByte('[') catch return 4;
    var status: u8 = 0;
    var shown: usize = 0;
    for (files) |path| {
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const result = probe.run(arena.allocator(), ctx.io, path) catch |e| {
            switch (e) {
                error.NotInstalled => {
                    cli.warn(ctx, "ffprobe not found: install FFmpeg to read video and audio files", .{});
                    return 3;
                },
                error.Failed, error.InvalidProbe => cli.warn(ctx, "{s}: not a readable media file", .{path}),
                error.Timeout => cli.warn(ctx, "{s}: ffprobe took too long", .{path}),
                error.TooMuchOutput => cli.warn(ctx, "{s}: ffprobe wrote too much output", .{path}),
                error.OutOfMemory => cli.warn(ctx, "out of memory", .{}),
            }
            status = 1;
            continue;
        };
        if (as_json) {
            if (shown > 0) w.writeByte(',') catch return 4;
            probe.writeJson(w, path, result) catch return 4;
        } else {
            if (shown > 0) w.writeByte('\n') catch return 4;
            probe.writeText(w, path, result) catch return 4;
        }
        shown += 1;
    }
    if (as_json) w.writeAll("]\n") catch return 4;
    w.flush() catch return 4;
    return status;
}
