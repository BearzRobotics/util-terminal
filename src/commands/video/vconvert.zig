// SPDX-License-Identifier: GPL-2.0-or-later
//! vconvert: convert videos with ffmpeg. The result is written under a
//! temporary name and renamed when complete.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const convert = root.media.video.convert;
const frames = root.media.video.frames;
const probe = root.media.video.probe;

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
    \\      --help            display this help and exit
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
;

var interrupted: std.atomic.Value(bool) = .init(false);

fn onInterrupt(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

/// Note an interrupt instead of dying of it, so the temporary file can be
/// removed. ffmpeg gets the signal too, and stops.
fn catchInterrupt() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onInterrupt },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
}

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

    var p = getopt.Parser.init(ctx, "t:o:d:cw:r:q:s:l:afQn", &.{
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
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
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
    const inputs = p.operands.items;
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

    if (!s.print) catchInterrupt();
    var status: u8 = 0;
    for (inputs) |input| {
        var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const target = output orelse (outputName(arena, input, directory, format.?) catch return 1);
        const rc = one(ctx, arena, input, target, s, output == null) catch 1;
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

/// NAME.EXT beside the input, or in `directory`.
fn outputName(arena: Allocator, input: []const u8, directory: ?[]const u8, format: convert.Format) ![]const u8 {
    const stem = std.fs.path.stem(input);
    const name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ stem, @tagName(format) });
    const dir = directory orelse std.fs.path.dirname(input) orelse return name;
    return std.fs.path.join(arena, &.{ dir, name });
}

fn fileUrl(arena: Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "file:{s}", .{path});
}

fn one(ctx: cli.Context, arena: Allocator, input: []const u8, target: []const u8, s: Settings, announce: bool) !u8 {
    const cwd = Io.Dir.cwd();
    const in_stat = cwd.statFile(ctx.io, input, .{}) catch {
        cli.warn(ctx, "{s}: no such file", .{input});
        return 1;
    };
    if (in_stat.kind != .file) {
        cli.warn(ctx, "{s}: not a regular file", .{input});
        return 1;
    }
    if (!s.print) if (cwd.statFile(ctx.io, target, .{})) |out_stat| {
        if (out_stat.inode == in_stat.inode and out_stat.size == in_stat.size) {
            cli.warn(ctx, "{s}: the result would replace the input; name another with --output", .{target});
            return 1;
        }
        if (!s.force) {
            cli.warn(ctx, "{s}: exists (use --force to replace it)", .{target});
            return 1;
        }
    } else |_| {};

    // Beside the target, so that the rename cannot cross file systems, with
    // the same extension, by which ffmpeg chooses the container.
    const partial = try std.fmt.allocPrint(arena, "{s}{s}.{s}.{d}.part.{s}", .{
        std.fs.path.dirname(target) orelse "",
        if (std.fs.path.dirname(target) != null) "/" else "",
        std.fs.path.stem(target),
        std.os.linux.getpid(),
        @tagName(s.options.format),
    });
    const args = try convert.argv(arena, try fileUrl(arena, input), try fileUrl(arena, if (s.print) target else partial), s.options);

    var buf: [1024]u8 = undefined;
    if (s.print) {
        var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
        for (args, 0..) |a, i| {
            // The progress options are of no use by hand.
            if (std.mem.eql(u8, a, "-progress") or std.mem.eql(u8, a, "pipe:2") or std.mem.eql(u8, a, "-nostats")) continue;
            if (i > 0) try out.interface.writeByte(' ');
            try writeShell(&out.interface, a);
        }
        try out.interface.writeByte('\n');
        try out.interface.flush();
        return 0;
    }

    // The length is only for the percentage; ffmpeg judges the file itself.
    var total: ?f64 = null;
    if (probe.run(arena, ctx.io, input)) |info| {
        if (info.duration) |d| total = d - s.options.start;
    } else |_| {}
    if (s.options.duration) |d| total = if (total) |t| @min(t, d) else d;

    var child = std.process.spawn(ctx.io, .{ .argv = args, .stdin = .ignore, .stdout = .ignore, .stderr = .pipe }) catch |e| {
        if (e == error.FileNotFound) {
            cli.warn(ctx, "ffmpeg not found: install FFmpeg to convert videos", .{});
            return 3;
        }
        cli.warn(ctx, "cannot start ffmpeg", .{});
        return 1;
    };
    const progress = !s.quiet and (Io.File.stderr().isTty(ctx.io) catch false);
    follow(ctx, child.stderr.?, input, total, progress);
    const term = child.wait(ctx.io) catch null;

    if (interrupted.load(.monotonic)) {
        cwd.deleteFile(ctx.io, partial) catch {};
        return 130;
    }
    const ok = term != null and term.? == .exited and term.?.exited == 0;
    if (!ok) {
        cwd.deleteFile(ctx.io, partial) catch {};
        cli.warn(ctx, "{s}: could not be converted", .{input});
        return 1;
    }
    publish(ctx, partial, target, s.force) catch |e| {
        cwd.deleteFile(ctx.io, partial) catch {};
        if (e == error.PathAlreadyExists) cli.warn(ctx, "{s}: exists (use --force to replace it)", .{target}) else cli.warn(ctx, "{s}: cannot be written", .{target});
        return 1;
    };
    if (announce) {
        var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
        try out.interface.print("{s}\n", .{target});
        try out.interface.flush();
    }
    return 0;
}

/// Give the finished file its name, replacing another only with `force`.
fn publish(ctx: cli.Context, from: []const u8, to: []const u8, force: bool) !void {
    const cwd = Io.Dir.cwd();
    if (!force) {
        if (Io.Dir.renamePreserve(cwd, from, cwd, to, ctx.io)) return else |e| {
            // Some file systems cannot promise not to replace; look first.
            if (e != error.OperationUnsupported) return e;
            if (cwd.statFile(ctx.io, to, .{})) |_| return error.PathAlreadyExists else |_| {}
        }
    }
    try Io.Dir.rename(cwd, from, cwd, to, ctx.io);
}

/// Read ffmpeg's reports to the end, showing progress and passing on what it
/// says with control characters removed.
fn follow(ctx: cli.Context, pipe: Io.File, input: []const u8, total: ?f64, progress: bool) void {
    var buf: [4096]u8 = undefined;
    var reader = pipe.readerStreaming(ctx.io, &buf);
    var shown: u32 = 101;
    var err_buf: [1024]u8 = undefined;
    var err = Io.File.stderr().writerStreaming(ctx.io, &err_buf);
    const w = &err.interface;
    var name_buf: [200]u8 = undefined;
    const name = clean(&name_buf, std.fs.path.basename(input));
    while (true) {
        const line = (reader.interface.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => {
                reader.interface.tossBuffered();
                continue;
            },
            error.ReadFailed => break,
        }) orelse break;
        switch (convert.readLine(line)) {
            .position => |at| {
                const t = total orelse continue;
                if (!progress or t <= 0) continue;
                const percent: u32 = @intFromFloat(std.math.clamp(at / t * 100, 0, 100));
                if (percent == shown) continue;
                shown = percent;
                w.print("\r{s}: {d}%", .{ name, percent }) catch {};
                w.flush() catch {};
            },
            .report => {},
            .message => {
                if (shown <= 100) w.writeByte('\n') catch {};
                shown = 101;
                var message_buf: [500]u8 = undefined;
                w.print("ffmpeg: {s}\n", .{clean(&message_buf, line)}) catch {};
                w.flush() catch {};
            },
        }
    }
    if (shown <= 100) w.writeByte('\n') catch {};
    w.flush() catch {};
}

/// `text` as it may be written to a terminal, cut to the buffer.
fn clean(out: []u8, text: []const u8) []const u8 {
    var n = @min(out.len, text.len);
    while (n > 0 and n < text.len and text[n] & 0xC0 == 0x80) n -= 1;
    const valid = std.unicode.utf8ValidateSlice(text[0..n]);
    for (out[0..n], text[0..n]) |*d, c| d.* = if (c < 0x20 or c == 0x7f or (!valid and c >= 0x80)) '?' else c;
    return out[0..n];
}

/// One argument, quoted for a POSIX shell if it needs it.
fn writeShell(w: *Io.Writer, arg: []const u8) Io.Writer.Error!void {
    var plain = arg.len > 0;
    for (arg) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_./:=+,", c) == null) plain = false;
    }
    if (plain) return w.writeAll(arg);
    try w.writeByte('\'');
    for (arg) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    try w.writeByte('\'');
}

test "names of results" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a/b.webm", try outputName(arena.allocator(), "a/b.mp4", null, .webm));
    try std.testing.expectEqualStrings("out/b.gif", try outputName(arena.allocator(), "a/b.mp4", "out", .gif));
    try std.testing.expectEqualStrings("b.mp4", try outputName(arena.allocator(), "b.mov", null, .mp4));
}

test "quoting for the shell" {
    var buf: [100]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeShell(&w, "file:it's here.mp4");
    try std.testing.expectEqualStrings("'file:it'\\''s here.mp4'", w.buffered());
}

test "help text names every option" {
    inline for (.{ "--to", "--output", "--output-dir", "--copy", "--width", "--fps", "--crf", "--start", "--length", "--no-audio", "--force", "--quiet", "--print-command" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}
