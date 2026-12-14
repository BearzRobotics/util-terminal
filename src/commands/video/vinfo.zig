// SPDX-License-Identifier: GPL-2.0-or-later
//! vinfo: display video and audio file metadata. Thin frontend over
//! `media/video/probe.zig`, which runs ffprobe.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const probe = root.media.video.probe;

const help_text =
    \\Usage: vinfo [OPTION]... FILE...
    \\Display the container, duration, streams, chapters and tags of video and
    \\audio files, as read by ffprobe (part of FFmpeg), which must be installed.
    \\
    \\  -a, --all           list every tag of the container, streams and chapters
    \\  -j, --json[=lines]  write a JSON array with one object per file
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 success; 1 a file could not be read as media; 2 usage
    \\error; 3 ffprobe is not installed; 4 output error.
    \\
    \\Examples:
    \\  vinfo movie.mkv
    \\  vinfo --json *.mp4 | jq '.[] | select(.duration > 3600) | .file'
    \\
    \\See vinfo(1) in the manual (man vinfo).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var as_json: ?root.pipeline.Json = null;
    var json_in = false;
    var all = false;
    var p = getopt.Parser.init(ctx, "hja", &.{
        .{ .name = "all", .id = 'a' },
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "json", .arg = .optional, .id = 'j' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "vinfo (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'a' => all = true,
            'j' => as_json = root.pipeline.jsonValue(ctx, o.arg) orelse return 2,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{})) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    root.pipeline.begin(w, as_json) catch return 4;
    var status: u8 = 0;
    var shown: usize = 0;
    for (files) |path| {
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const result = probe.run(arena.allocator(), ctx.io, path) catch |e| {
            switch (e) {
                error.NotInstalled => {
                    safe_text.warn(ctx, "ffprobe not found: install FFmpeg to read video and audio files", .{});
                    return 3;
                },
                error.Failed, error.InvalidProbe => safe_text.warn(ctx, "{s}: {s}", .{ path, safe_text.whyNotReadable(ctx, path) }),
                error.Timeout => safe_text.warn(ctx, "{s}: ffprobe took too long", .{path}),
                error.TooMuchOutput => safe_text.warn(ctx, "{s}: ffprobe wrote too much output", .{path}),
                error.OutOfMemory => safe_text.warn(ctx, "out of memory", .{}),
            }
            status = 1;
            continue;
        };
        if (as_json != null) {
            root.pipeline.separate(w, as_json, shown == 0) catch return 4;
            probe.writeJsonWith(w, path, result, all) catch return 4;
            root.pipeline.finish(w, as_json) catch return 4;
        } else {
            if (shown > 0) w.writeByte('\n') catch return 4;
            probe.writeTextWith(w, path, result, all) catch return 4;
        }
        shown += 1;
    }
    root.pipeline.end(w, as_json) catch return 4;
    w.flush() catch return 4;
    return status;
}
