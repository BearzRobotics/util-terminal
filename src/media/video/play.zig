// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What a terminal video player needs besides the terminal: how big to make
//! the frames, which frame rate to play at, and the command that makes raw
//! frames. Frames come from ffmpeg run as a child process (decision 0007),
//! which scales and converts them to RGBA and writes them to a pipe.

const std = @import("std");
const size = @import("../../terminal/size.zig");
const scale = @import("../image/scale.zig");

pub const Layout = struct {
    /// Size of each frame sent to the terminal, in pixels (even numbers).
    width: u32,
    height: u32,
    /// Where the terminal shows it, in cells.
    columns: u32,
    rows: u32,
    /// Cells to the left of and above it, to centre it.
    x: u32 = 0,
    y: u32 = 0,
    /// The box of `columns` by `rows` as the terminal is told it.
    side: size.Side = .{},

    /// The same place on screen, with one pixel a column and two a row, for a
    /// picture made of characters.
    pub fn inCharacters(l: Layout) Layout {
        var c = l;
        c.width = l.columns;
        c.height = l.rows * 2;
        return c;
    }
};

pub const Cells = struct { cols: u32, rows: u32, cell_width: u32, cell_height: u32, cell_known: bool = true };

/// Largest frame width tried when the user does not say. Chosen for what
/// terminals take (see `test bench`); a bigger frame is smoother in detail but
/// slower to send.
pub const default_max_width: u32 = 960;

/// Fit a `video_w` x `video_h` picture to the terminal's cells (one row stays
/// free for the cursor line), then cap the frame size at `max_width` pixels
/// wide: the terminal scales the frame up to the cells it was given.
pub fn layout(video_w: u32, video_h: u32, term: Cells, max_width: u32) Layout {
    const box_w = @max(term.cols, 1) * term.cell_width;
    const box_h = @max(@max(term.rows, 2) - 1, 1) * term.cell_height;
    // Shown size: as large as the box allows, keeping the aspect, even above
    // the video's own size (the terminal scales up).
    const shown = scaleUp(video_w, video_h, box_w, box_h);
    const columns = @max(1, @min(term.cols, divCeil(shown.width, term.cell_width)));
    const rows = @max(1, @min(@max(term.rows, 2) - 1, divCeil(shown.height, term.cell_height)));
    // Sent size: no larger than the video, the shown size or the cap.
    const cap_w = @min(@min(video_w, shown.width), max_width);
    const sent = scale.fit(video_w, video_h, cap_w, std.math.maxInt(u32) / 2);
    const side = size.oneSide(video_w, video_h, .{ .cols = columns, .rows = rows }, term.cell_width, term.cell_height, term.cell_known);
    return .{ .width = even(sent.width), .height = even(sent.height), .columns = columns, .rows = rows, .x = (@max(term.cols, columns) - columns) / 2, .y = (@max(term.rows, 2) - 1 -| rows) / 2, .side = side };
}

fn scaleUp(w: u32, h: u32, max_w: u32, max_h: u32) scale.Size {
    if (w == 0 or h == 0) return .{ .width = 1, .height = 1 };
    const by_width = @as(u64, max_w) * h <= @as(u64, max_h) * w;
    if (by_width) return .{ .width = max_w, .height = @intCast(@max(1, @as(u64, h) * max_w / w)) };
    return .{ .width = @intCast(@max(1, @as(u64, w) * max_h / h)), .height = max_h };
}

fn divCeil(a: u32, b: u32) u32 {
    return (a + b - 1) / b;
}

fn even(n: u32) u32 {
    return @max(2, n & ~@as(u32, 1));
}

/// Frames per second to play at: the user's choice, else the video's own rate
/// (or 25 if it is not known), never above `limit`.
pub fn chooseRate(requested: ?u32, video_fps: ?f64, limit: u32) u32 {
    if (requested) |r| return @min(@max(r, 1), limit);
    const v = video_fps orelse 25;
    const rounded: u32 = if (v >= 1 and v < 1000) @intFromFloat(@round(v)) else 25;
    return @min(@max(rounded, 1), limit);
}

pub const Options = struct {
    width: u32,
    height: u32,
    fps: u32,
    /// Seconds to skip at the start.
    start: f64 = 0,
    /// The stream the size was worked out from; ffmpeg would pick by itself.
    stream: ?u32 = null,
};

/// ffmpeg's command line: raw RGBA frames of `o.width` x `o.height` at `o.fps`
/// on standard output. `url` is `file:` plus the name, so a name that starts
/// with `-` cannot be taken for an option. Slices borrow from `arena`.
pub fn argv(arena: std.mem.Allocator, url: []const u8, o: Options) std.mem.Allocator.Error![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "ffmpeg", "-v", "error", "-nostdin", "-protocol_whitelist", "file" });
    if (o.start > 0) try a.appendSlice(arena, &.{ "-ss", try std.fmt.allocPrint(arena, "{d:.3}", .{o.start}) });
    try a.appendSlice(arena, &.{
        "-i", url,
    });
    if (o.stream) |index| try a.appendSlice(arena, &.{ "-map", try std.fmt.allocPrint(arena, "0:{d}", .{index}) });
    try a.appendSlice(arena, &.{
        "-an",                                                                                                            "-sn",
        "-dn",                                                                                                            "-vf",
        try std.fmt.allocPrint(arena, "fps={d},scale={d}:{d}:flags=bilinear,format=rgba", .{ o.fps, o.width, o.height }), "-f",
        "rawvideo",                                                                                                       "-pix_fmt",
        "rgba",                                                                                                           "pipe:1",
    });
    return a.items;
}

test "layout: a wide video in a wide terminal is capped, shown at the box size" {
    const t = std.testing;
    const term: Cells = .{ .cols = 200, .rows = 50, .cell_width = 10, .cell_height = 20 };
    const l = layout(1920, 1080, term, 640);
    try t.expectEqual(@as(u32, 640), l.width);
    try t.expectEqual(@as(u32, 360), l.height);
    // The box is 2000 x 980 pixels: the video fits by height, 1742 x 980.
    try t.expectEqual(@as(u32, 49), l.rows);
    try t.expectEqual(@as(u32, 175), l.columns);
    // Centred: 25 columns left over, none of the rows.
    try t.expectEqual(@as(u32, 12), l.x);
    try t.expectEqual(@as(u32, 0), l.y);
}

test "layout: a small video is not sent larger than it is, and stays inside the terminal" {
    const t = std.testing;
    const term: Cells = .{ .cols = 80, .rows = 24, .cell_width = 9, .cell_height = 18 };
    const l = layout(320, 240, term, 640);
    try t.expectEqual(@as(u32, 320), l.width);
    try t.expectEqual(@as(u32, 240), l.height);
    try t.expect(l.columns <= 80 and l.rows <= 23);
    try t.expect(l.columns >= 1 and l.rows >= 1);
}

test "layout: a tall video keeps its aspect ratio" {
    const t = std.testing;
    const term: Cells = .{ .cols = 120, .rows = 40, .cell_width = 10, .cell_height = 20 };
    const l = layout(1080, 1920, term, 640);
    // The box is 1200 x 780 pixels: the video fits by height, 438 x 780.
    try t.expectEqual(@as(u32, 438), l.width);
    try t.expectEqual(@as(u32, 778), l.height);
    try t.expectEqual(@as(u32, 39), l.rows);
}

test "chooseRate" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 24), chooseRate(null, 23.976, 30));
    try t.expectEqual(@as(u32, 30), chooseRate(null, 60, 30));
    try t.expectEqual(@as(u32, 25), chooseRate(null, null, 30));
    try t.expectEqual(@as(u32, 10), chooseRate(10, 60, 30));
    try t.expectEqual(@as(u32, 30), chooseRate(200, 24, 30));
}

test "argv names the file with file: and asks for rgba on a pipe" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = try argv(arena_state.allocator(), "file:-odd name.mp4", .{ .width = 640, .height = 360, .fps = 24, .start = 5 });
    try t.expectEqualStrings("ffmpeg", a[0]);
    var found_i = false;
    for (a, 0..) |x, i| {
        if (std.mem.eql(u8, x, "-i")) {
            found_i = true;
            try t.expectEqualStrings("file:-odd name.mp4", a[i + 1]);
        }
    }
    try t.expect(found_i);
    try t.expectEqualStrings("pipe:1", a[a.len - 1]);
    // Only files may be opened, said before the input it is for.
    const white = std.mem.indexOf(u8, std.mem.join(arena_state.allocator(), "\x00", a) catch "", "-protocol_whitelist\x00file\x00-ss\x005.000\x00-i\x00") != null;
    try t.expect(white);
    var vf: ?[]const u8 = null;
    for (a, 0..) |x, i| if (std.mem.eql(u8, x, "-vf")) {
        vf = a[i + 1];
    };
    try t.expectEqualStrings("fps=24,scale=640:360:flags=bilinear,format=rgba", vf.?);
}
