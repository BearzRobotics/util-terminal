// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Waveform pictures from decoded audio: the lowest and highest sample in each
//! stretch of the sound, drawn as vertical bars. Knows nothing about terminals
//! or files; `decode.zig` supplies the samples.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Peak = struct { min: i16, max: i16 };

/// Frames summarised by one block (about 21 ms at 48 kHz).
pub const block_frames: u32 = 1024;

/// Collects the peaks of the channels mixed down to one, block by block.
pub const Builder = struct {
    gpa: Allocator,
    blocks: std.ArrayList(Peak) = .empty,
    lo: i32 = std.math.maxInt(i32),
    hi: i32 = std.math.minInt(i32),
    in_block: u32 = 0,
    /// Frames seen in all.
    frames: u64 = 0,

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Builder) void {
        b.blocks.deinit(b.gpa);
    }

    /// Add whole frames of interleaved samples.
    pub fn feed(b: *Builder, samples: []const i16, channels: u32) Allocator.Error!void {
        const ch: usize = @max(channels, 1);
        var i: usize = 0;
        while (i + ch <= samples.len) : (i += ch) {
            var sum: i32 = 0;
            for (samples[i..][0..ch]) |s| sum += s;
            const mono = @divTrunc(sum, @as(i32, @intCast(ch)));
            b.lo = @min(b.lo, mono);
            b.hi = @max(b.hi, mono);
            b.in_block += 1;
            b.frames += 1;
            if (b.in_block == block_frames) try b.flush();
        }
    }

    fn flush(b: *Builder) Allocator.Error!void {
        if (b.in_block == 0) return;
        try b.blocks.append(b.gpa, .{ .min = @intCast(b.lo), .max = @intCast(b.hi) });
        b.lo = std.math.maxInt(i32);
        b.hi = std.math.minInt(i32);
        b.in_block = 0;
    }

    /// Close the last, shorter block. Call once after the last `feed`.
    pub fn finish(b: *Builder) Allocator.Error!void {
        try b.flush();
    }
};

/// Reduce (or repeat) `blocks` to exactly `n` columns. The result belongs to
/// the caller.
pub fn columns(gpa: Allocator, blocks: []const Peak, n: usize) Allocator.Error![]Peak {
    const out = try gpa.alloc(Peak, n);
    for (out, 0..) |*o, c| {
        if (blocks.len == 0) {
            o.* = .{ .min = 0, .max = 0 };
            continue;
        }
        const a: usize = @intCast(@as(u64, c) * blocks.len / n);
        const z: usize = @max(a + 1, @as(usize, @intCast(@as(u64, c + 1) * blocks.len / n)));
        var lo: i16 = std.math.maxInt(i16);
        var hi: i16 = std.math.minInt(i16);
        for (blocks[a..@min(z, blocks.len)]) |p| {
            lo = @min(lo, p.min);
            hi = @max(hi, p.max);
        }
        o.* = .{ .min = lo, .max = hi };
    }
    return out;
}

/// Scale so the loudest sample reaches full scale (does nothing for silence).
pub fn normalize(peaks: []Peak) void {
    var loudest: i32 = 0;
    for (peaks) |p| loudest = @max(loudest, @as(i32, @intCast(@max(@abs(@as(i32, p.min)), @abs(@as(i32, p.max))))));
    if (loudest == 0 or loudest >= 32767) return;
    for (peaks) |*p| {
        p.min = @intCast(std.math.clamp(@divTrunc(@as(i32, p.min) * 32767, loudest), -32768, 32767));
        p.max = @intCast(std.math.clamp(@divTrunc(@as(i32, p.max) * 32767, loudest), -32768, 32767));
    }
}

/// The pixel rows (0 at the top, of `h`) a bar for `p` covers. Silence is a
/// one pixel line in the middle.
pub fn span(p: Peak, h: u32) struct { top: u32, bottom: u32 } {
    const last: f64 = @floatFromInt(h - 1);
    const hi: f64 = @as(f64, @floatFromInt(p.max)) / 32768.0;
    const lo: f64 = @as(f64, @floatFromInt(p.min)) / 32768.0;
    const top: f64 = @floor((1.0 - @min(hi, 1.0)) / 2.0 * last + 0.0001);
    const bottom: f64 = @ceil((1.0 - @max(lo, -1.0)) / 2.0 * last - 0.0001);
    const t: u32 = @intFromFloat(std.math.clamp(top, 0, last));
    var b: u32 = @intFromFloat(std.math.clamp(bottom, 0, last));
    if (b < t) b = t;
    return .{ .top = t, .bottom = b };
}

pub const background = [4]u8{ 20, 22, 30, 255 };
pub const bar = [4]u8{ 90, 200, 255, 255 };
pub const centre = [4]u8{ 60, 64, 80, 255 };

/// RGBA pixels, `peaks.len` wide and `h` high. The result belongs to the caller.
pub fn renderRgba(gpa: Allocator, peaks: []const Peak, h: u32) Allocator.Error![]u8 {
    const w = peaks.len;
    const out = try gpa.alloc(u8, w * h * 4);
    var i: usize = 0;
    while (i < w * h) : (i += 1) @memcpy(out[i * 4 ..][0..4], &background);
    const mid = (h - 1) / 2;
    for (0..w) |x| @memcpy(out[(mid * w + x) * 4 ..][0..4], &centre);
    for (peaks, 0..) |p, x| {
        const s = span(p, h);
        var y = s.top;
        while (y <= s.bottom) : (y += 1) @memcpy(out[(@as(usize, y) * w + x) * 4 ..][0..4], &bar);
    }
    return out;
}

/// As `renderRgba`, each column `col_px` pixels wide (so the picture is
/// `peaks.len * col_px` wide), with a one pixel gap between columns when they
/// are wide enough to show one.
pub fn renderStretched(gpa: Allocator, peaks: []const Peak, col_px: u32, h: u32) Allocator.Error![]u8 {
    const w: usize = peaks.len * col_px;
    const out = try gpa.alloc(u8, w * h * 4);
    var i: usize = 0;
    while (i < w * h) : (i += 1) @memcpy(out[i * 4 ..][0..4], &background);
    const mid = (h - 1) / 2;
    for (0..w) |x| @memcpy(out[(mid * w + x) * 4 ..][0..4], &centre);
    const gap: u32 = if (col_px >= 4) 1 else 0;
    for (peaks, 0..) |p, c| {
        const s = span(p, h);
        for (0..col_px - gap) |dx| {
            const x = c * col_px + dx;
            var y = s.top;
            while (y <= s.bottom) : (y += 1) @memcpy(out[(@as(usize, y) * w + x) * 4 ..][0..4], &bar);
        }
    }
    return out;
}

/// The waveform as `rows` lines of block characters, two pixel rows to a
/// character. No trailing newline after the last line.
pub fn renderText(w: *Io.Writer, peaks: []const Peak, rows: u32) Io.Writer.Error!void {
    const h = rows * 2;
    for (0..rows) |r| {
        if (r > 0) try w.writeAll("\n");
        for (peaks) |p| {
            const s = span(p, h);
            const upper = s.top <= 2 * r and 2 * r <= s.bottom;
            const lower = s.top <= 2 * r + 1 and 2 * r + 1 <= s.bottom;
            try w.writeAll(if (upper and lower) "\u{2588}" else if (upper) "\u{2580}" else if (lower) "\u{2584}" else " ");
        }
    }
}

/// `m:ss` or `h:mm:ss`.
pub fn clock(buf: []u8, seconds: f64) []const u8 {
    const total: u64 = @intFromFloat(std.math.clamp(seconds, 0, 1e15));
    return (if (total >= 3600)
        std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ total / 3600, total / 60 % 60, total % 60 })
    else
        std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ total / 60, total % 60 })) catch "";
}

test "Builder mixes channels and closes the last block" {
    const t = std.testing;
    var b = Builder.init(t.allocator);
    defer b.deinit();
    // Stereo: left 1000, right -1000 mix to 0; then a loud frame.
    var s: [2 * 1500]i16 = undefined;
    for (0..1500) |i| {
        s[i * 2] = if (i == 1200) 20000 else 1000;
        s[i * 2 + 1] = if (i == 1200) 20000 else -1000;
    }
    try b.feed(&s, 2);
    try b.finish();
    try t.expectEqual(@as(usize, 2), b.blocks.items.len);
    try t.expectEqual(@as(u64, 1500), b.frames);
    try t.expectEqual(Peak{ .min = 0, .max = 0 }, b.blocks.items[0]);
    try t.expectEqual(Peak{ .min = 0, .max = 20000 }, b.blocks.items[1]);
}

test "columns reduces and repeats" {
    const t = std.testing;
    const blocks = [_]Peak{ .{ .min = -1, .max = 1 }, .{ .min = -5, .max = 2 }, .{ .min = -3, .max = 9 }, .{ .min = 0, .max = 4 } };
    const two = try columns(t.allocator, &blocks, 2);
    defer t.allocator.free(two);
    try t.expectEqual(Peak{ .min = -5, .max = 2 }, two[0]);
    try t.expectEqual(Peak{ .min = -3, .max = 9 }, two[1]);
    const eight = try columns(t.allocator, &blocks, 8);
    defer t.allocator.free(eight);
    try t.expectEqual(blocks[0], eight[0]);
    try t.expectEqual(blocks[0], eight[1]);
    try t.expectEqual(blocks[3], eight[7]);
    const none = try columns(t.allocator, &.{}, 3);
    defer t.allocator.free(none);
    try t.expectEqual(Peak{ .min = 0, .max = 0 }, none[2]);
}

test "span: full scale fills the height, silence is the middle line" {
    const t = std.testing;
    const full = span(.{ .min = -32768, .max = 32767 }, 16);
    try t.expectEqual(@as(u32, 0), full.top);
    try t.expectEqual(@as(u32, 15), full.bottom);
    const quiet = span(.{ .min = 0, .max = 0 }, 15);
    try t.expectEqual(@as(u32, 7), quiet.top);
    try t.expectEqual(quiet.top, quiet.bottom);
    const up = span(.{ .min = 0, .max = 16384 }, 17);
    try t.expect(up.top < 8 and up.bottom >= 8);
}

test "normalize brings the loudest peak to full scale" {
    var p = [_]Peak{ .{ .min = -1000, .max = 500 }, .{ .min = -200, .max = 2000 } };
    normalize(&p);
    try std.testing.expectEqual(@as(i16, 32767), p[1].max);
    try std.testing.expect(p[0].min < -15000);
    var silent = [_]Peak{.{ .min = 0, .max = 0 }};
    normalize(&silent);
    try std.testing.expectEqual(@as(i16, 0), silent[0].max);
}

test "renderRgba draws bars over a background" {
    const t = std.testing;
    const peaks = [_]Peak{ .{ .min = -32768, .max = 32767 }, .{ .min = 0, .max = 0 } };
    const px = try renderRgba(t.allocator, &peaks, 5);
    defer t.allocator.free(px);
    try t.expectEqual(@as(usize, 2 * 5 * 4), px.len);
    // Column 0 is bar all the way down; column 1 only the middle line (row 2).
    try t.expectEqualSlices(u8, &bar, px[0..4]);
    try t.expectEqualSlices(u8, &bar, px[(4 * 2) * 4 ..][0..4]);
    try t.expectEqualSlices(u8, &background, px[(1 * 2 + 1) * 4 ..][0..4]);
    try t.expectEqualSlices(u8, &bar, px[(2 * 2 + 1) * 4 ..][0..4]);
}

test "renderText: a loud column is full, silence is a line" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    const peaks = [_]Peak{ .{ .min = -32768, .max = 32767 }, .{ .min = 0, .max = 0 } };
    try renderText(&w, &peaks, 2);
    // Four pixel rows: the quiet column has pixel row 1 (the lower half of
    // text row 0, "▄") and nothing in the lower text row.
    try t.expectEqualStrings("\u{2588}\u{2584}\n\u{2588}\u{2580}", w.buffered());
}

test "clock" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0:05", clock(&b, 5.9));
    try std.testing.expectEqualStrings("1:01:01", clock(&b, 3661));
}

test "renderStretched makes each column col_px wide" {
    const t = std.testing;
    const peaks = [_]Peak{ .{ .min = -32768, .max = 32767 }, .{ .min = 0, .max = 0 } };
    const px = try renderStretched(t.allocator, &peaks, 4, 5);
    defer t.allocator.free(px);
    try t.expectEqual(@as(usize, 8 * 5 * 4), px.len);
    // Column 0: pixels 0-2 are bar, pixel 3 is the gap (background at row 0).
    try t.expectEqualSlices(u8, &bar, px[2 * 4 ..][0..4]);
    try t.expectEqualSlices(u8, &background, px[3 * 4 ..][0..4]);
}
