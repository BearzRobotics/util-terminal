// SPDX-License-Identifier: GPL-2.0-or-later
//! vconvert: convert videos with ffmpeg. The result is written under a
//! temporary name and renamed when complete.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const convert = root.media.video.convert;
const frames = root.media.video.frames;
const probe = root.media.video.probe;
const job = @import("../convert_job.zig");

const help_text =
    \\Usage: vconvert [OPTION]... FILE...
    \\Convert videos to MP4, WebM, Matroska or GIF (needs ffmpeg from FFmpeg).
    \\
    \\  -t, --to=FORMAT       mp4, webm, mkv or gif (default: by the name given
    \\                          with --output, else mp4)
    \\  -o, --output=FILE     write to FILE (one input only)
    \\  -d, --output-dir=DIR  write into DIR
    \\  -c, --copy            change the container only; nothing is encoded again
    \\  -w, --width=PIXELS    make the picture this wide (16-8192)
    \\  -r, --fps=N           frames a second (1-240)
    \\  -q, --crf=N           quality of mp4, webm, mkv: lower is better (0-63)
    \\  -s, --start=TIME      begin here: seconds or [[H:]M:]S
    \\  -l, --length=TIME     take this much
    \\  -a, --no-audio        leave the sound out
    \\  -f, --force           replace files that exist
    \\  -Q, --quiet           show no progress
    \\  -n, --print-command   write the ffmpeg command and do nothing
    \\      --json-in         files from JSON records on stdin
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Without --output, the result is the input's name with the new extension,
    \\and its name is printed. MP4 and Matroska are H.264 and AAC, WebM is VP9
    \\and Opus. A GIF is 480 pixels wide at most and 10 frames a second unless
    \\said otherwise.
    \\
    \\Exit status: 0 success; 1 something could not be converted; 2 usage error;
    \\3 ffmpeg is missing; 130 interrupted.
    \\
    \\Examples:
    \\  vconvert -t webm talk.mkv
    \\  vconvert -s 1:30 -l 10 -o clip.gif talk.mkv
    \\  vconvert -c -t mp4 recording.mkv
    \\
    \\See vconvert(1) in the manual (man vconvert).
    \\
;

const Settings = struct {
    options: convert.Options = .{ .format = .mp4 },
    force: bool = false,
    quiet: bool = false,
    print: bool = false,
};

pub fn main(ctx: cli.Context) u8 {
    var s: Settings = .{};
    var format: ?convert.Format = null;
    var output: ?[]const u8 = null;
    var directory: ?[]const u8 = null;

    var json_in = false;
    var p = getopt.Parser.init(ctx, "ht:o:d:cw:r:q:s:l:afQn", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "to", .arg = .required, .id = 't' },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "output-dir", .arg = .required, .id = 'd' },
        .{ .name = "copy", .id = 'c' },
        .{ .name = "width", .arg = .required, .id = 'w' },
        .{ .name = "fps", .arg = .required, .id = 'r' },
        .{ .name = "crf", .arg = .required, .id = 'q' },
        .{ .name = "start", .arg = .required, .id = 's' },
        .{ .name = "length", .arg = .required, .id = 'l' },
        .{ .name = "no-audio", .id = 'a' },
        .{ .name = "force", .id = 'f' },
        .{ .name = "quiet", .id = 'Q' },
        .{ .name = "print-command", .id = 'n' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "vconvert (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            't' => format = std.meta.stringToEnum(convert.Format, o.arg.?) orelse {
                getopt.usageError(ctx, "invalid format: '{s}' (use mp4, webm, mkv or gif)", .{o.arg.?});
                return 2;
            },
            'o' => output = o.arg.?,
            'd' => directory = o.arg.?,
            'c' => s.options.copy = true,
            'w' => s.options.width = number(u32, o.arg.?, 16, 8192) orelse return bad(ctx, "width", o.arg.?),
            'r' => s.options.fps = number(u32, o.arg.?, 1, 240) orelse return bad(ctx, "frame rate", o.arg.?),
            'q' => s.options.crf = number(u8, o.arg.?, 0, 63) orelse return bad(ctx, "quality", o.arg.?),
            's' => s.options.start = frames.parseTime(o.arg.?) orelse return bad(ctx, "time", o.arg.?),
            'l' => {
                const t = frames.parseTime(o.arg.?) orelse return bad(ctx, "time", o.arg.?);
                if (t <= 0) return bad(ctx, "time", o.arg.?);
                s.options.duration = t;
            },
            'a' => s.options.audio = false,
            'f' => s.force = true,
            'Q' => s.quiet = true,
            'n' => s.print = true,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const inputs = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .changes_files = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (inputs.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }
    if (output != null and (inputs.len > 1 or directory != null)) {
        getopt.usageError(ctx, "--output takes one input and no --output-dir", .{});
        return 2;
    }
    if (format == null) {
        format = .mp4;
        if (output) |name| {
            const ext = std.fs.path.extension(name);
            format = (if (ext.len > 1) std.meta.stringToEnum(convert.Format, ext[1..]) else null) orelse {
                getopt.usageError(ctx, "cannot tell the format from '{s}'; say it with --to", .{name});
                return 2;
            };
        }
    }
    s.options.format = format.?;
    if (s.options.copy and (s.options.width != null or s.options.fps != null or s.options.crf != null or format.? == .gif)) {
        getopt.usageError(ctx, "--copy cannot change the picture", .{});
        return 2;
    }

    if (!s.print) job.catchInterrupt();
    var status: u8 = 0;
    // A result may not be one of the inputs, or one result another.
    var claims: job.Claims = .init(ctx, inputs);
    defer claims.deinit(ctx);
    for (inputs) |input| {
        var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const target = output orelse (job.outputName(arena, input, directory, @tagName(format.?)) catch return 1);
        const rc = one(ctx, arena, &claims, input, target, s, output == null) catch 1;
        if (rc == 3 or rc == 130) return rc;
        status = @max(status, rc);
    }
    return status;
}

fn number(comptime T: type, text: []const u8, min: T, max: T) ?T {
    const v = std.fmt.parseInt(T, text, 10) catch return null;
    return if (v >= min and v <= max) v else null;
}

fn bad(ctx: cli.Context, what: []const u8, value: []const u8) u8 {
    getopt.usageError(ctx, "invalid {s}: '{s}'", .{ what, value });
    return 2;
}

fn fileUrl(arena: Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "file:{s}", .{path});
}

fn one(ctx: cli.Context, arena: Allocator, claims: *job.Claims, input: []const u8, target: []const u8, s: Settings, announce: bool) !u8 {
    if (!s.print and !job.mayWrite(ctx, claims.*, input, target, s.force)) return 1;
    const extension = @tagName(s.options.format);
    const partial = try job.partialName(arena, target, extension);
    const args = try convert.argv(arena, try fileUrl(arena, input), try fileUrl(arena, if (s.print) target else partial), s.options);

    var buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    if (s.print) {
        try job.writeCommand(&out.interface, args);
        try out.interface.flush();
        return 0;
    }

    // The length is only for the percentage; ffmpeg judges the file itself.
    var total: ?f64 = null;
    if (probe.run(arena, ctx.io, input)) |info| {
        // Said once, so that nothing is lost without a word.
        if (!(s.options.copy and s.options.format == .mkv)) {
            var left_out: usize = 0;
            for (info.streams) |st| {
                if (st.kind == .subtitle or st.kind == .data or st.kind == .attachment) left_out += 1;
            }
            if (left_out > 0 and s.options.format != .gif) safe_text.warn(ctx, "{s}: {d} subtitle, data or attachment stream(s) are not kept (--copy to mkv keeps everything)", .{ input, left_out });
        }
        if (info.duration) |d| {
            if (s.options.start >= d) {
                safe_text.warn(ctx, "{s}: --start is past the end ({d:.1} s long)", .{ input, d });
                return 1;
            }
            total = d - s.options.start;
        }
    } else |_| {}
    if (s.options.duration) |d| total = if (total) |t| @min(t, d) else d;

    const progress = !s.quiet and (Io.File.stderr().isTty(ctx.io) catch false);
    switch (job.ffmpeg(ctx, .{ .argv = args, .input = input, .total = total, .progress = progress })) {
        .done => {},
        .failed => {
            job.discard(ctx.io, partial);
            safe_text.warn(ctx, "{s}: could not be converted", .{input});
            return 1;
        },
        .no_ffmpeg => return 3,
        .interrupted => {
            job.discard(ctx.io, partial);
            return 130;
        },
    }
    if (!job.publish(ctx, partial, target, s.force)) return 1;
    claims.wrote(ctx, target);
    if (announce) {
        try safe_text.writeLine(&out.interface, target, safe_text.stdoutIsTerminal(ctx));
        try out.interface.flush();
    }
    return 0;
}

test "help text names every option" {
    inline for (.{ "--to", "--output", "--output-dir", "--copy", "--width", "--fps", "--crf", "--start", "--length", "--no-audio", "--force", "--quiet", "--print-command" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}
