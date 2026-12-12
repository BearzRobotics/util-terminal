// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The ffmpeg command for a conversion, and its progress reports.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Format = enum { mp4, webm, mkv, gif };

pub const Options = struct {
    format: Format,
    /// Move the streams into the new container without encoding them again.
    copy: bool = false,
    /// Width in pixels; the height keeps the shape.
    width: ?u32 = null,
    fps: ?u32 = null,
    /// The encoder's constant quality: lower is better.
    crf: ?u8 = null,
    start: f64 = 0,
    duration: ?f64 = null,
    audio: bool = true,
};

/// A GIF wider or faster than this is very large.
const gif_width = 480;
const gif_fps = 10;

/// `input` and `output` are `file:` names, so that neither can be taken for
/// an option or another protocol. The output must not exist.
pub fn argv(arena: Allocator, input: []const u8, output: []const u8, o: Options) Allocator.Error![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "ffmpeg", "-v", "error", "-nostdin", "-n", "-nostats", "-progress", "pipe:2", "-protocol_whitelist", "file" });
    if (o.start > 0) try a.appendSlice(arena, &.{ "-ss", try std.fmt.allocPrint(arena, "{d:.3}", .{o.start}) });
    try a.appendSlice(arena, &.{ "-i", input });
    if (o.duration) |d| try a.appendSlice(arena, &.{ "-t", try std.fmt.allocPrint(arena, "{d:.3}", .{d}) });

    if (o.copy) {
        // Matroska holds anything; the others get the first picture and all the sound.
        if (o.format == .mkv) try a.appendSlice(arena, &.{ "-map", "0" }) else try mapKept(arena, &a, o);
        try a.appendSlice(arena, &.{ "-c", "copy" });
        if (!o.audio) try a.append(arena, "-an");
    } else if (o.format == .gif) {
        // One palette made from the whole picture looks far better than the
        // fixed one.
        const filter = try std.fmt.allocPrint(arena, "fps={d},scale='min({d},iw)':-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse", .{
            o.fps orelse gif_fps, o.width orelse gif_width,
        });
        try a.appendSlice(arena, &.{ "-an", "-vf", filter, "-loop", "0" });
    } else {
        // Encoders for these want even sizes.
        const scale = if (o.width) |w|
            try std.fmt.allocPrint(arena, "scale={d}:-2", .{w - w % 2})
        else
            "scale=trunc(iw/2)*2:trunc(ih/2)*2";
        const filter = if (o.fps) |f| try std.fmt.allocPrint(arena, "fps={d},{s}", .{ f, scale }) else scale;
        try mapKept(arena, &a, o);
        try a.appendSlice(arena, &.{ "-vf", filter, "-pix_fmt", "yuv420p" });
        const webm = o.format == .webm;
        const crf = try std.fmt.allocPrint(arena, "{d}", .{o.crf orelse @as(u8, if (webm) 32 else 23)});
        if (webm)
            try a.appendSlice(arena, &.{ "-c:v", "libvpx-vp9", "-crf", crf, "-b:v", "0", "-row-mt", "1" })
        else
            try a.appendSlice(arena, &.{ "-c:v", "libx264", "-crf", crf });
        if (!o.audio)
            try a.append(arena, "-an")
        else if (webm)
            try a.appendSlice(arena, &.{ "-c:a", "libopus", "-b:a", "128k" })
        else
            try a.appendSlice(arena, &.{ "-c:a", "aac", "-b:a", "160k" });
        // The index at the front, so playing can start before all has arrived.
        if (o.format == .mp4) try a.appendSlice(arena, &.{ "-movflags", "+faststart" });
    }
    try a.append(arena, output);
    return a.items;
}

/// The first picture and every sound track (not one picked by ffmpeg's own
/// rules): subtitles and other streams are not carried into these containers.
fn mapKept(arena: Allocator, a: *std.ArrayList([]const u8), o: Options) Allocator.Error!void {
    try a.appendSlice(arena, &.{ "-map", "0:v:0?" });
    if (o.audio) try a.appendSlice(arena, &.{ "-map", "0:a?" });
}

pub const Line = union(enum) {
    /// How far the output has got, in seconds.
    position: f64,
    /// The rest of a progress report.
    report,
    /// Something ffmpeg has to say.
    message,
};

/// What one line of ffmpeg's output is.
pub fn readLine(line: []const u8) Line {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return .message;
    const key = line[0..eq];
    const value = std.mem.trim(u8, line[eq + 1 ..], " \r");
    if (std.mem.eql(u8, key, "out_time_us")) {
        const us = std.fmt.parseInt(i64, value, 10) catch return .report;
        return .{ .position = @as(f64, @floatFromInt(@max(us, 0))) / 1e6 };
    }
    const keys = [_][]const u8{ "frame", "fps", "bitrate", "total_size", "out_time_ms", "out_time", "dup_frames", "drop_frames", "speed", "progress" };
    for (keys) |k| if (std.mem.eql(u8, key, k)) return .report;
    if (std.mem.startsWith(u8, key, "stream_")) return .report;
    return .message;
}

/// The argument that follows `option`.
fn after(args: []const []const u8, option: []const u8) []const u8 {
    for (args[0 .. args.len - 1], 0..) |a, i| if (std.mem.eql(u8, a, option)) return args[i + 1];
    return "";
}

fn has(args: []const []const u8, word: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, word)) return true;
    return false;
}

test "names are only ever files, and nothing is overwritten" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const a = try argv(arena.allocator(), "file:-i.mp4", "file:out.mp4", .{ .format = .mp4, .width = 321, .start = 2 });
    try t.expect(has(a, "-n") and has(a, "-nostdin") and has(a, "file:-i.mp4") and has(a, "scale=320:-2"));
    try t.expectEqualStrings("file:out.mp4", a[a.len - 1]);
    const copy = try argv(arena.allocator(), "file:a", "file:b", .{ .format = .mkv, .copy = true, .audio = false });
    try t.expect(has(copy, "copy") and has(copy, "-an") and !has(copy, "libx264"));
}

test "progress and messages" {
    try std.testing.expectEqual(Line{ .position = 1.5 }, readLine("out_time_us=1500000"));
    try std.testing.expectEqual(Line.report, readLine("out_time_us=N/A"));
    try std.testing.expectEqual(Line.report, readLine("stream_0_0_q=28.0"));
    try std.testing.expectEqual(Line.message, readLine("file:x: No such file or directory"));
    try std.testing.expectEqual(Line.message, readLine("[mp4 @ 0x1] a=b is wrong"));
}

test "every format reads only files, seeks before the input and writes the output last" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const codec = [_]struct { Format, []const u8 }{ .{ .mp4, "libx264" }, .{ .webm, "libvpx-vp9" }, .{ .mkv, "libx264" }, .{ .gif, "" } };
    for (codec) |c| {
        const a = try argv(arena.allocator(), "file:in", "file:out", .{ .format = c[0], .start = 2, .duration = 3, .crf = 19, .fps = 12 });
        try t.expectEqualStrings("file", after(a, "-protocol_whitelist"));
        try t.expectEqualStrings("2.000", after(a, "-ss"));
        try t.expectEqualStrings("file:in", after(a, "-i"));
        try t.expectEqualStrings("3.000", after(a, "-t"));
        try t.expectEqualStrings("-ss", a[10]);
        try t.expectEqualStrings("-i", a[12]);
        try t.expectEqualStrings("file:out", a[a.len - 1]);
        try t.expect(std.mem.startsWith(u8, after(a, "-vf"), "fps=12"));
        try t.expectEqualStrings(c[1], after(a, "-c:v"));
        if (c[0] != .gif) try t.expectEqualStrings("19", after(a, "-crf"));
        // All the sound is kept, not the one track ffmpeg would pick.
        if (c[0] != .gif) try t.expect(std.mem.indexOf(u8, std.mem.join(arena.allocator(), " ", a) catch "", "-map 0:v:0? -map 0:a?") != null);
    }
}
