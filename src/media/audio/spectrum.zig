// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Spectrograms from decoded audio: how loud each frequency is as the sound
//! goes on. Knows nothing about terminals or files; `decode.zig` supplies the
//! samples.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Samples in one transform, and how far apart transforms start.
pub const window = 2048;
const hop = window / 2;
/// Frequencies kept, from 0 up to just below half the sample rate.
pub const bins = window / 2;
/// Time slices kept. A longer sound is averaged into them, so memory does not
/// grow with its length.
const max_slices = 4096;

/// Levels are in decibels, 0 for a full-scale sine wave. Anything at or below
/// this is silence.
pub const floor_db: f32 = -100;

pub const Builder = struct {
    gpa: Allocator,
    /// `bins` mean powers for each finished slice.
    slices: std.ArrayList(f32) = .empty,
    /// The slice being filled, and the transforms that go into one.
    sum: [bins]f32 = @splat(0),
    in_slice: u32 = 0,
    per_slice: u32 = 1,
    samples: [window]f32 = undefined,
    filled: usize = 0,
    transforms: u64 = 0,

    pub fn init(gpa: Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Builder) void {
        b.slices.deinit(b.gpa);
    }

    pub fn count(b: *const Builder) usize {
        return b.slices.items.len / bins;
    }

    /// Add whole frames of interleaved samples; the channels are mixed.
    pub fn feed(b: *Builder, samples: []const i16, channels: u32) Allocator.Error!void {
        const ch: usize = @max(channels, 1);
        var i: usize = 0;
        while (i + ch <= samples.len) : (i += ch) {
            var sum: i32 = 0;
            for (samples[i..][0..ch]) |s| sum += s;
            b.samples[b.filled] = @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(ch)) / 32768.0;
            b.filled += 1;
            if (b.filled == window) {
                try b.transform();
                std.mem.copyForwards(f32, b.samples[0 .. window - hop], b.samples[hop..]);
                b.filled = window - hop;
            }
        }
    }

    /// Take in what is left. Call once after the last `feed`.
    pub fn finish(b: *Builder) Allocator.Error!void {
        // A sound shorter than one window is padded with silence.
        if (b.transforms == 0 and b.filled > 0) {
            @memset(b.samples[b.filled..], 0);
            try b.transform();
        }
        if (b.in_slice > 0) try b.close();
    }

    fn transform(b: *Builder) Allocator.Error!void {
        var re: [window]f32 = undefined;
        var im: [window]f32 = @splat(0);
        for (&re, b.samples, 0..) |*r, s, n| {
            // Hann window.
            const a = 2.0 * std.math.pi * @as(f32, @floatFromInt(n)) / window;
            r.* = s * (0.5 - 0.5 * @cos(a));
        }
        fft(&re, &im);
        // A full-scale sine has magnitude window/4 under this window.
        const scale: f32 = 4.0 / @as(f32, window);
        for (&b.sum, re[0..bins], im[0..bins]) |*p, x, y| p.* += (x * x + y * y) * scale * scale;
        b.transforms += 1;
        b.in_slice += 1;
        if (b.in_slice == b.per_slice) try b.close();
    }

    fn close(b: *Builder) Allocator.Error!void {
        for (&b.sum) |*p| p.* /= @floatFromInt(b.in_slice);
        try b.slices.appendSlice(b.gpa, &b.sum);
        b.sum = @splat(0);
        b.in_slice = 0;
        if (b.count() < max_slices) return;
        // Full: average neighbours, and let each new slice cover twice as long.
        const s = b.slices.items;
        for (0..max_slices / 2) |i| {
            for (0..bins) |k| s[i * bins + k] = (s[2 * i * bins + k] + s[(2 * i + 1) * bins + k]) / 2;
        }
        b.slices.shrinkRetainingCapacity(max_slices / 2 * bins);
        b.per_slice *= 2;
    }

    /// Levels for a picture `width` by `height`, row by row from the top (the
    /// highest frequency). A cell covering several frequencies shows the
    /// loudest, so a pure tone does not vanish. The caller owns the result.
    pub fn grid(b: *const Builder, gpa: Allocator, width: usize, height: usize) Allocator.Error![]f32 {
        const out = try gpa.alloc(f32, width * height);
        const n = b.count();
        for (0..width) |x| {
            const first = if (n == 0) 0 else x * n / width;
            const end = if (n == 0) 0 else @min(n, @max(first + 1, (x + 1) * n / width));
            for (0..height) |y| {
                const band = height - 1 - y;
                const lo = band * bins / height;
                const hi = @min(bins, @max(lo + 1, (band + 1) * bins / height));
                var loudest: f32 = 0;
                for (lo..hi) |k| {
                    var mean: f32 = 0;
                    for (first..end) |t| mean += b.slices.items[t * bins + k];
                    if (end > first) mean /= @floatFromInt(end - first);
                    loudest = @max(loudest, mean);
                }
                out[y * width + x] = if (loudest > 0) @max(floor_db, 10 * std.math.log10(loudest)) else floor_db;
            }
        }
        return out;
    }
};

/// In-place radix-2 transform; the length is a power of two.
fn fft(re: *[window]f32, im: *[window]f32) void {
    var j: usize = 0;
    for (1..window) |i| {
        var bit: usize = window >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j |= bit;
        if (i < j) {
            std.mem.swap(f32, &re[i], &re[j]);
            std.mem.swap(f32, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= window) : (len <<= 1) {
        const angle = -2.0 * std.math.pi / @as(f32, @floatFromInt(len));
        for (0..len / 2) |k| {
            const wr = @cos(angle * @as(f32, @floatFromInt(k)));
            const wi = @sin(angle * @as(f32, @floatFromInt(k)));
            var i: usize = k;
            while (i < window) : (i += len) {
                const o = i + len / 2;
                const tr = re[o] * wr - im[o] * wi;
                const ti = re[o] * wi + im[o] * wr;
                re[o] = re[i] - tr;
                im[o] = im[i] - ti;
                re[i] += tr;
                im[i] += ti;
            }
        }
    }
}

/// Shift the levels so the loudest is 0 dB (silence stays silence).
pub fn normalize(levels: []f32) void {
    var loudest: f32 = floor_db;
    for (levels) |v| loudest = @max(loudest, v);
    if (loudest <= floor_db) return;
    for (levels) |*v| {
        if (v.* > floor_db) v.* -= loudest;
    }
}

/// Dark through purple and orange to pale yellow as the level rises.
pub fn colour(db: f32) [4]u8 {
    const stops = [_][3]f32{ .{ 0, 0, 0 }, .{ 40, 10, 90 }, .{ 130, 20, 110 }, .{ 210, 60, 60 }, .{ 250, 150, 20 }, .{ 255, 250, 180 } };
    const at = std.math.clamp((db - floor_db) / -floor_db, 0, 1) * (stops.len - 1);
    const i: usize = @min(stops.len - 2, @as(usize, @intFromFloat(at)));
    const f = at - @as(f32, @floatFromInt(i));
    var out: [4]u8 = .{ 0, 0, 0, 255 };
    for (0..3) |c| out[c] = @intFromFloat(stops[i][c] + (stops[i + 1][c] - stops[i][c]) * f);
    return out;
}

/// RGBA pixels for the levels `grid` gave. The caller owns the result.
pub fn renderRgba(gpa: Allocator, levels: []const f32) Allocator.Error![]u8 {
    const out = try gpa.alloc(u8, levels.len * 4);
    for (levels, 0..) |v, i| @memcpy(out[i * 4 ..][0..4], &colour(v));
    return out;
}

/// The levels as lines of shading characters, one cell a level, without a
/// final newline.
pub fn renderText(w: *Io.Writer, levels: []const f32, width: usize) Io.Writer.Error!void {
    const shades = [_][]const u8{ " ", "\u{2591}", "\u{2592}", "\u{2593}", "\u{2588}" };
    for (levels, 0..) |v, i| {
        if (i > 0 and i % width == 0) try w.writeByte('\n');
        // Below -80 dB is left blank.
        const top: f32 = shades.len - 1;
        const step = std.math.clamp((v + 80) / 80 * top, 0, top);
        try w.writeAll(shades[@intFromFloat(@ceil(step))]);
    }
}

test "a tone shows at its own frequency" {
    const t = std.testing;
    var b = Builder.init(t.allocator);
    defer b.deinit();
    // A full-scale sine exactly on bin 256, a quarter of the way up.
    var s: [8192]i16 = undefined;
    for (&s, 0..) |*v, n| v.* = @intFromFloat(32767 * @sin(2.0 * std.math.pi * 256.0 * @as(f32, @floatFromInt(n)) / window));
    try b.feed(&s, 1);
    try b.finish();
    try t.expectEqual(@as(usize, 7), b.count());
    const g = try b.grid(t.allocator, 2, 4);
    defer t.allocator.free(g);
    // Rows from the top: the third from the top holds bins 256 to 511.
    try t.expectApproxEqAbs(@as(f32, 0), g[2 * 2], 0.1);
    try t.expect(g[0] < -60);
    try t.expect(g[3 * 2] < -3);
}

test "short and silent sounds, and a long one stays bounded" {
    const t = std.testing;
    var short = Builder.init(t.allocator);
    defer short.deinit();
    try short.feed(&[_]i16{ 0, 0, 0 }, 1);
    try short.finish();
    try t.expectEqual(@as(usize, 1), short.count());
    const g = try short.grid(t.allocator, 3, 2);
    defer t.allocator.free(g);
    for (g) |v| try t.expectEqual(floor_db, v);

    var long = Builder.init(t.allocator);
    defer long.deinit();
    const quiet: [hop]i16 = @splat(0);
    for (0..max_slices + 10) |_| try long.feed(&quiet, 1);
    try long.finish();
    try t.expect(long.count() < max_slices);
    try t.expectEqual(@as(u32, 2), long.per_slice);
}

test "shading and normalising" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try renderText(&w, &.{ floor_db, 0, -40, floor_db }, 2);
    try t.expectEqualStrings(" \u{2588}\n\u{2592} ", w.buffered());
    var levels = [_]f32{ -30, -50, floor_db };
    normalize(&levels);
    try t.expectEqualSlices(f32, &.{ 0, -20, floor_db }, &levels);
}
