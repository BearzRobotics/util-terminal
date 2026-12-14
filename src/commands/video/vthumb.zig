// SPDX-License-Identifier: GPL-2.0-or-later
//! vthumb: write a still frame, or a grid of evenly spaced frames, of a
//! video as a PNG. Thin frontend over `media/video/frames.zig`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const job = @import("../convert_job.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const frames = root.media.video.frames;
const probe = root.media.video.probe;

const help_text =
    \\Usage: vthumb [OPTION]... FILE
    \\Write a still frame of a video as a PNG, to standard output or a file.
    \\Needs ffmpeg and ffprobe (FFmpeg) to be installed.
    \\
    \\  -s, --time=T        position: seconds or [[H:]M:]S (default: 10% of the
    \\                        video's length)
    \\  -w, --width=PX      frame width in pixels, 16-4096 (default 480)
    \\      --tiles=CxR     instead, C x R frames evenly spaced over the video,
    \\                        in a grid (at most 64 frames)
    \\  -o, --output=FILE   write FILE instead of standard output
    \\  -f, --force         let --output replace a file that exists
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Standard output must not be a terminal: write to a file or pipe to icat,
    \\for example: vthumb movie.mkv | icat -
    \\
    \\Exit status: 0 success; 1 no frame could be made; 2 usage error; 3 ffmpeg
    \\is not installed; 4 output error.
    \\
    \\Examples:
    \\  vthumb movie.mkv | icat -
    \\  vthumb --tiles=4x3 -w 240 -o storyboard.png movie.mkv
    \\  vthumb -s 1:30:00 -o frame.png movie.mkv
    \\
    \\See vthumb(1) in the manual (man vthumb).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var o: frames.Options = .{};
    var at_given = false;
    var output: ?[]const u8 = null;
    var force = false;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hs:w:o:f", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "time", .arg = .required, .id = 's' },
        .{ .name = "width", .arg = .required, .id = 'w' },
        .{ .name = "tiles", .arg = .required, .id = 1100 },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "force", .id = 'f' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |opt| switch (opt.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "vthumb (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            's' => {
                o.at = frames.parseTime(opt.arg.?) orelse {
                    getopt.usageError(ctx, "invalid time: '{s}'", .{opt.arg.?});
                    return 2;
                };
                at_given = true;
            },
            'w' => {
                const n = std.fmt.parseInt(u32, opt.arg.?, 10) catch 0;
                if (n < frames.min_width or n > frames.max_width) {
                    getopt.usageError(ctx, "invalid width: '{s}'", .{opt.arg.?});
                    return 2;
                }
                o.width = n;
            },
            1100 => o.tiles = frames.parseTiles(opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid tiles: '{s}' (use CxR, at most {d} frames)", .{ opt.arg.?, frames.max_tiles });
                return 2;
            },
            'o' => output = opt.arg.?,
            'f' => force = true,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const operands = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .one = true, .changes_files = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (operands.len != 1) {
        if (operands.len == 0)
            getopt.usageError(ctx, "missing file operand", .{})
        else
            getopt.usageError(ctx, "extra operand '{s}'", .{operands[1]});
        return 2;
    }
    if (o.tiles != null and at_given) {
        getopt.usageError(ctx, "--time and --tiles cannot be used together", .{});
        return 2;
    }
    if (output == null and (Io.File.stdout().isTty(ctx.io) catch false)) {
        safe_text.warn(ctx, "not writing an image to a terminal; use --output FILE or pipe to icat", .{});
        return 4;
    }

    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const path = operands[0];
    // The length of the video decides the default position and the tile spacing.
    if (!at_given or o.tiles != null) {
        const info = probe.run(arena.allocator(), ctx.io, path) catch |e| return probeFailed(ctx, path, e);
        const dur = root.media.video.filter.videoDuration(info) orelse 0;
        if (o.tiles != null) {
            if (dur <= 0) {
                safe_text.warn(ctx, "{s}: the length of the video is unknown, so --tiles cannot place the frames", .{path});
                return 1;
            }
            o.duration = dur;
        } else o.at = dur * 0.1;
    }
    const png = frames.make(arena.allocator(), ctx.io, path, o) catch |e| {
        switch (e) {
            error.NotInstalled => {
                safe_text.warn(ctx, "ffmpeg not found: install FFmpeg to make thumbnails", .{});
                return 3;
            },
            error.Failed, error.NoFrame => safe_text.warn(ctx, "{s}: no frame could be made (not a video, or the position is past the end)", .{path}),
            error.Timeout => safe_text.warn(ctx, "{s}: ffmpeg took too long", .{path}),
            error.TooMuchOutput => safe_text.warn(ctx, "{s}: the frame is too large", .{path}),
            error.OutOfMemory => safe_text.warn(ctx, "out of memory", .{}),
            error.InvalidOptions => safe_text.warn(ctx, "invalid options", .{}),
        }
        return 1;
    };
    if (output) |file| {
        if (!job.mayWrite(ctx, .{}, path, file, force)) return 1;
        // Under a name of its own, then renamed: a link at the name is
        // replaced, never written through, and a failure keeps the old file.
        job.writeBeside(ctx.io, arena.allocator(), file, png, force, .default_file) catch {
            safe_text.warn(ctx, "{s}: cannot write", .{file});
            return 4;
        };
        return 0;
    }
    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    out.interface.writeAll(png) catch return 4;
    out.interface.flush() catch return 4;
    return 0;
}

fn probeFailed(ctx: cli.Context, path: []const u8, e: probe.RunError) u8 {
    switch (e) {
        error.NotInstalled => {
            safe_text.warn(ctx, "ffprobe not found: install FFmpeg to make thumbnails", .{});
            return 3;
        },
        else => {
            safe_text.warn(ctx, "{s}: {s}", .{ path, safe_text.whyNotReadable(ctx, path) });
            return 1;
        },
    }
}
