// SPDX-License-Identifier: GPL-2.0-or-later
//! aconvert: convert audio files with ffmpeg, keeping tags and covers.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const convert = root.media.audio.convert;
const frames = root.media.video.frames;
const probe = root.media.video.probe;
const job = @import("../convert_job.zig");

const help_text =
    \\Usage: aconvert [OPTION]... FILE...
    \\Convert audio files, or the sound of videos (needs ffmpeg from FFmpeg).
    \\
    \\  -t, --to=FORMAT       mp3, m4a, ogg, opus, flac or wav (default: by the
    \\                          name given with --output, else mp3)
    \\  -o, --output=FILE     write to FILE (one input only)
    \\  -d, --output-dir=DIR  write into DIR
    \\  -b, --bitrate=KBIT    kilobits a second (8-512; mp3, m4a, ogg, opus)
    \\  -r, --rate=HZ         samples a second (8000-384000)
    \\  -C, --channels=N      1 for mono, 2 for stereo, up to 8
    \\  -s, --start=TIME      begin here: seconds or [[H:]M:]S
    \\  -l, --length=TIME     take this much
    \\  -f, --force           replace files that exist
    \\  -Q, --quiet           show no progress
    \\  -n, --print-command   write the ffmpeg command and do nothing
    \\      --json-in         files from JSON records on stdin
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Without --output, the result is the input's name with the new extension,
    \\and its name is printed. Tags are kept; a cover picture is kept in mp3,
    \\m4a and flac.
    \\
    \\Exit status: 0 success; 1 something could not be converted; 2 usage error;
    \\3 ffmpeg is missing; 130 interrupted.
    \\
    \\Examples:
    \\  aconvert -t opus -b 96 album/*.flac
    \\  aconvert -t mp3 talk.mp4
    \\  aconvert -s 0:30 -l 15 -o ring.ogg song.mp3
    \\
    \\See aconvert(1) in the manual (man aconvert).
    \\
;

const Settings = struct {
    options: convert.Options = .{ .format = .mp3 },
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
    var p = getopt.Parser.init(ctx, "ht:o:d:b:r:C:s:l:fQn", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "to", .arg = .required, .id = 't' },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "output-dir", .arg = .required, .id = 'd' },
        .{ .name = "bitrate", .arg = .required, .id = 'b' },
        .{ .name = "rate", .arg = .required, .id = 'r' },
        .{ .name = "channels", .arg = .required, .id = 'C' },
        .{ .name = "start", .arg = .required, .id = 's' },
        .{ .name = "length", .arg = .required, .id = 'l' },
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
            getopt.version_id => return if (cli.writeStdout(ctx.io, "aconvert (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            't' => format = std.meta.stringToEnum(convert.Format, o.arg.?) orelse {
                getopt.usageError(ctx, "invalid format: '{s}' (use mp3, m4a, ogg, opus, flac or wav)", .{o.arg.?});
                return 2;
            },
            'o' => output = o.arg.?,
            'd' => directory = o.arg.?,
            'b' => s.options.bitrate = number(u32, o.arg.?, 8, 512) orelse return bad(ctx, "bit rate", o.arg.?),
            'r' => s.options.rate = number(u32, o.arg.?, 8000, 384_000) orelse return bad(ctx, "sample rate", o.arg.?),
            'C' => s.options.channels = number(u8, o.arg.?, 1, 8) orelse return bad(ctx, "number of channels", o.arg.?),
            's' => s.options.start = frames.parseTime(o.arg.?) orelse return bad(ctx, "time", o.arg.?),
            'l' => {
                const t = frames.parseTime(o.arg.?) orelse return bad(ctx, "time", o.arg.?);
                if (t <= 0) return bad(ctx, "time", o.arg.?);
                s.options.duration = t;
            },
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
        format = .mp3;
        if (output) |name| {
            const ext = std.fs.path.extension(name);
            format = (if (ext.len > 1) std.meta.stringToEnum(convert.Format, ext[1..]) else null) orelse {
                getopt.usageError(ctx, "cannot tell the format from '{s}'; say it with --to", .{name});
                return 2;
            };
        }
    }
    s.options.format = format.?;
    if (s.options.bitrate != null and format.?.lossless()) {
        getopt.usageError(ctx, "--bitrate means nothing for {s}", .{@tagName(format.?)});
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

/// Bits in a sample of the file, if its header says.
fn sampleBits(ctx: cli.Context, arena: Allocator, path: []const u8) ?u32 {
    var file = Io.Dir.cwd().openFile(ctx.io, path, .{}) catch return null;
    defer file.close(ctx.io);
    const head = arena.alloc(u8, 64 * 1024) catch return null;
    const n = file.readPositionalAll(ctx.io, head, 0) catch return null;
    const size = file.length(ctx.io) catch return null;
    const info = (root.media.audio.info.read(arena, head[0..n], &.{}, size) catch return null) orelse return null;
    return info.bits;
}

fn one(ctx: cli.Context, arena: Allocator, claims: *job.Claims, input: []const u8, target: []const u8, s: Settings, announce: bool) !u8 {
    if (!s.print and !job.mayWrite(ctx, claims.*, input, target, s.force)) return 1;
    var options = s.options;
    if (options.format == .wav) options.bits = sampleBits(ctx, arena, input);
    const partial = try job.partialName(arena, target, @tagName(options.format));
    const args = try convert.argv(arena, try fileUrl(arena, input), try fileUrl(arena, if (s.print) target else partial), options);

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
        if (info.duration) |d| {
            if (options.start >= d) {
                safe_text.warn(ctx, "{s}: --start is past the end ({d:.1} s long)", .{ input, d });
                return 1;
            }
            total = d - options.start;
        }
    } else |_| {}
    if (options.duration) |d| total = if (total) |t| @min(t, d) else d;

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
    inline for (.{ "--to", "--output", "--output-dir", "--bitrate", "--rate", "--channels", "--start", "--length", "--force", "--quiet", "--print-command" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}
