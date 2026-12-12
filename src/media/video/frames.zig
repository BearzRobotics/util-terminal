// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Still frames from video files, made by running ffmpeg (decision 0007) and
//! reading back one PNG. Knows nothing about terminals. ffmpeg decodes
//! untrusted files in its own process; only its PNG output is read here, and
//! only as bytes.

const std = @import("std");
const Io = std.Io;

pub const Tiles = struct { cols: u32, rows: u32 };

pub const Options = struct {
    /// Seconds into the video for a single frame.
    at: f64 = 0,
    /// Width of one frame in pixels; the height keeps the aspect ratio.
    width: u32 = 480,
    /// More than one frame: this many, evenly spaced over `duration`, in a grid.
    tiles: ?Tiles = null,
    /// Length of the video, needed for tiles.
    duration: f64 = 0,
};

pub const max_tiles = 64;
pub const min_width = 16;
pub const max_width = 4096;

/// Parse a position: seconds (`90`, `1.5`) or `[[H:]M:]S[.f]` (`1:30`, `0:01:30.5`).
pub fn parseTime(text: []const u8) ?f64 {
    if (text.len == 0) return null;
    var total: f64 = 0;
    var parts = std.mem.splitScalar(u8, text, ':');
    var n: u32 = 0;
    while (parts.next()) |p| : (n += 1) {
        if (n == 3 or p.len == 0) return null;
        const v = std.fmt.parseFloat(f64, p) catch return null;
        if (!std.math.isFinite(v) or v < 0) return null;
        total = total * 60 + v;
    }
    return total;
}

/// Parse `CxR` (for example `4x2`).
pub fn parseTiles(text: []const u8) ?Tiles {
    const x = std.mem.indexOfScalar(u8, text, 'x') orelse return null;
    const c = std.fmt.parseInt(u32, text[0..x], 10) catch return null;
    const r = std.fmt.parseInt(u32, text[x + 1 ..], 10) catch return null;
    // Each factor first: the product of two large ones does not fit a u32.
    if (c == 0 or r == 0 or c > max_tiles or r > max_tiles or c * r > max_tiles) return null;
    return .{ .cols = c, .rows = r };
}

pub const RunError = error{ NotInstalled, Failed, Timeout, TooMuchOutput, NoFrame, OutOfMemory, InvalidOptions };

/// Largest PNG accepted back from ffmpeg.
pub const max_output = 64 * 1024 * 1024;
pub const timeout_seconds = 120;

/// The ffmpeg arguments for `path_url` (already a `file:` URL) with `o`.
/// Everything is allocated from `arena`.
pub fn argv(arena: std.mem.Allocator, path_url: []const u8, o: Options) RunError![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "ffmpeg", "-v", "error", "-nostdin" });
    const frames: u32 = if (o.tiles) |t| t.cols * t.rows else 1;
    if (o.width < min_width or o.width > max_width) return error.InvalidOptions;
    if (o.tiles != null and !(o.duration > 0)) return error.InvalidOptions;
    var i: u32 = 0;
    while (i < frames) : (i += 1) {
        const at = if (o.tiles != null)
            o.duration * (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(frames))
        else
            o.at;
        // An input option: each input names it for itself.
        try a.appendSlice(arena, &.{ "-protocol_whitelist", "file", "-ss", try std.fmt.allocPrint(arena, "{d:.3}", .{at}), "-i", path_url });
    }
    // One scaled stream per input, joined into rows and the rows into a column.
    var f: std.Io.Writer.Allocating = .init(arena);
    const w = &f.writer;
    i = 0;
    while (i < frames) : (i += 1) w.print("[{d}:v]scale=iw*sar:ih,scale={d}:-2,setsar=1[s{d}];", .{ i, o.width, i }) catch return error.OutOfMemory;
    if (o.tiles) |t| {
        var r: u32 = 0;
        while (r < t.rows) : (r += 1) {
            var c: u32 = 0;
            while (c < t.cols) : (c += 1) w.print("[s{d}]", .{r * t.cols + c}) catch return error.OutOfMemory;
            w.print("hstack=inputs={d}[r{d}];", .{ t.cols, r }) catch return error.OutOfMemory;
        }
        r = 0;
        while (r < t.rows) : (r += 1) w.print("[r{d}]", .{r}) catch return error.OutOfMemory;
        w.print("vstack=inputs={d}[out]", .{t.rows}) catch return error.OutOfMemory;
    } else {
        w.writeAll("[s0]null[out]") catch return error.OutOfMemory;
    }
    try a.appendSlice(arena, &.{ "-filter_complex", f.written(), "-map", "[out]", "-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "pipe:1" });
    return a.items;
}

/// Make the frame (or grid of frames) of `path` as PNG bytes owned by `arena`.
pub fn make(arena: std.mem.Allocator, io: Io, path: []const u8, o: Options) RunError![]u8 {
    const url = try std.fmt.allocPrint(arena, "file:{s}", .{path});
    const args = try argv(arena, url, o);
    const res = std.process.run(arena, io, .{
        .argv = args,
        .stdout_limit = .limited(max_output),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_seconds), .clock = .awake } },
    }) catch |e| return switch (e) {
        error.FileNotFound => error.NotInstalled,
        error.StreamTooLong => error.TooMuchOutput,
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
    switch (res.term) {
        .exited => |code| if (code != 0) return error.Failed,
        else => return error.Failed,
    }
    if (!std.mem.startsWith(u8, res.stdout, "\x89PNG\r\n\x1a\n")) return error.NoFrame;
    return res.stdout;
}

test "parseTime: seconds and clock forms; rejects junk" {
    const t = std.testing;
    try t.expectEqual(@as(?f64, 90), parseTime("90"));
    try t.expectEqual(@as(?f64, 1.5), parseTime("1.5"));
    try t.expectEqual(@as(?f64, 90), parseTime("1:30"));
    try t.expectEqual(@as(?f64, 3690.5), parseTime("1:01:30.5"));
    try t.expect(parseTime("") == null);
    try t.expect(parseTime("-1") == null);
    try t.expect(parseTime("1:2:3:4") == null);
    try t.expect(parseTime("1::2") == null);
    try t.expect(parseTime("nan") == null);
    try t.expect(parseTime("inf") == null);
}

test "parseTiles" {
    const t = std.testing;
    try t.expectEqual(Tiles{ .cols = 4, .rows = 2 }, parseTiles("4x2").?);
    try t.expect(parseTiles("0x2") == null);
    try t.expect(parseTiles("9x9") == null);
    try t.expect(parseTiles("4") == null);
    try t.expect(parseTiles("ax2") == null);
}

/// The argument after each occurrence of `flag`.
fn after(arena: std.mem.Allocator, args: []const []const u8, flag: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args[0 .. args.len - 1], 0..) |a, i| {
        if (std.mem.eql(u8, a, flag)) try out.append(arena, args[i + 1]);
    }
    return out.items;
}

test "argv: one frame, and a grid of evenly spaced frames" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const t = std.testing;
    const one = try argv(al, "file:x.mp4", .{ .at = 12.5, .width = 320 });
    try t.expectEqualStrings("ffmpeg", one[0]);
    try t.expectEqualStrings("12.500", (try after(al, one, "-ss"))[0]);
    try t.expectEqual(@as(usize, 1), (try after(al, one, "-i")).len);
    try t.expectEqualStrings("file:x.mp4", (try after(al, one, "-i"))[0]);
    try t.expectEqualStrings("[0:v]scale=iw*sar:ih,scale=320:-2,setsar=1[s0];[s0]null[out]", (try after(al, one, "-filter_complex"))[0]);
    try t.expectEqualStrings("file", (try after(al, one, "-protocol_whitelist"))[0]);
    try t.expectEqualStrings("pipe:1", one[one.len - 1]);

    const grid = try argv(al, "file:x.mp4", .{ .width = 100, .tiles = .{ .cols = 2, .rows = 2 }, .duration = 40 });
    const times = try after(al, grid, "-ss");
    try t.expectEqual(@as(usize, 4), times.len);
    // Each input has its own list of what it may open.
    try t.expectEqual(@as(usize, 4), (try after(al, grid, "-protocol_whitelist")).len);
    try t.expectEqualStrings("5.000", times[0]);
    try t.expectEqualStrings("15.000", times[1]);
    try t.expectEqualStrings("35.000", times[3]);
    const filter = (try after(al, grid, "-filter_complex"))[0];
    try t.expect(std.mem.indexOf(u8, filter, "[s0][s1]hstack=inputs=2[r0];[s2][s3]hstack=inputs=2[r1];[r0][r1]vstack=inputs=2[out]") != null);
    try t.expectError(error.InvalidOptions, argv(al, "file:x", .{ .width = 5 }));
    try t.expectError(error.InvalidOptions, argv(al, "file:x", .{ .tiles = .{ .cols = 2, .rows = 1 } }));
}

test "huge tile counts are refused, not multiplied" {
    try std.testing.expect(parseTiles("65536x65536") == null);
    try std.testing.expect(parseTiles("4294967295x2") == null);
}
