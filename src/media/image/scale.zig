// SPDX-License-Identifier: GPL-2.0-or-later
//! Shrinking 8-bit RGBA pictures. Knows nothing about terminals.
//!
//! Area averaging: every destination pixel is the mean of the source pixels
//! it covers, weighted by alpha so transparent pixels do not darken edges.
//! Enlarging is not done.

const std = @import("std");

pub const Size = struct { width: u32, height: u32 };

/// The largest size no bigger than `max_w` x `max_h` that keeps the aspect
/// ratio of `w` x `h`. Never larger than the original and never zero.
pub fn fit(w: u32, h: u32, max_w: u32, max_h: u32) Size {
    if (w == 0 or h == 0 or max_w == 0 or max_h == 0) return .{ .width = 1, .height = 1 };
    if (w <= max_w and h <= max_h) return .{ .width = w, .height = h };
    // Compare w/max_w with h/max_h without division.
    const by_width = @as(u64, max_w) * h <= @as(u64, max_h) * w;
    if (by_width) {
        const nh: u64 = @max(1, @as(u64, h) * max_w / w);
        return .{ .width = max_w, .height = @intCast(nh) };
    }
    const nw: u64 = @max(1, @as(u64, w) * max_h / h);
    return .{ .width = @intCast(nw), .height = max_h };
}

pub const Error = error{ OutOfMemory, InvalidSize };

/// Scale `src` (`sw` x `sh` RGBA) to `dw` x `dh`, which must not exceed it.
/// The result belongs to the caller.
pub fn shrink(gpa: std.mem.Allocator, src: []const u8, sw: u32, sh: u32, dw: u32, dh: u32) Error![]u8 {
    if (sw == 0 or sh == 0 or dw == 0 or dh == 0 or dw > sw or dh > sh) return error.InvalidSize;
    if (src.len != @as(usize, sw) * sh * 4) return error.InvalidSize;
    const out = try gpa.alloc(u8, @as(usize, dw) * dh * 4);
    errdefer gpa.free(out);
    var dy: u32 = 0;
    while (dy < dh) : (dy += 1) {
        const y0: u32 = @intCast(@as(u64, dy) * sh / dh);
        const y1: u32 = @max(y0 + 1, @as(u32, @intCast(@as(u64, dy + 1) * sh / dh)));
        var dx: u32 = 0;
        while (dx < dw) : (dx += 1) {
            const x0: u32 = @intCast(@as(u64, dx) * sw / dw);
            const x1: u32 = @max(x0 + 1, @as(u32, @intCast(@as(u64, dx + 1) * sw / dw)));
            var r: u64 = 0;
            var g: u64 = 0;
            var b: u64 = 0;
            var a: u64 = 0;
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const p = (@as(usize, y) * sw + x) * 4;
                    const pa: u64 = src[p + 3];
                    r += @as(u64, src[p]) * pa;
                    g += @as(u64, src[p + 1]) * pa;
                    b += @as(u64, src[p + 2]) * pa;
                    a += pa;
                }
            }
            const n: u64 = @as(u64, y1 - y0) * (x1 - x0);
            const o = (@as(usize, dy) * dw + dx) * 4;
            if (a == 0) {
                @memset(out[o..][0..4], 0);
            } else {
                out[o] = @intCast((r + a / 2) / a);
                out[o + 1] = @intCast((g + a / 2) / a);
                out[o + 2] = @intCast((b + a / 2) / a);
                out[o + 3] = @intCast((a + n / 2) / n);
            }
        }
    }
    return out;
}

test "fit keeps the aspect ratio, never enlarges, never gives zero" {
    const t = std.testing;
    try t.expectEqual(Size{ .width = 50, .height = 25 }, fit(200, 100, 50, 50));
    try t.expectEqual(Size{ .width = 25, .height = 50 }, fit(100, 200, 50, 50));
    try t.expectEqual(Size{ .width = 10, .height = 10 }, fit(10, 10, 50, 50));
    try t.expectEqual(Size{ .width = 50, .height = 1 }, fit(10000, 10, 50, 50));
    try t.expectEqual(Size{ .width = 1, .height = 1 }, fit(0, 5, 50, 50));
}

test "shrink averages blocks and weights by alpha" {
    const t = std.testing;
    const a = t.allocator;
    // 2x2: black, white / white, black, all opaque, to 1x1 -> grey.
    const px = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255 };
    const one = try shrink(a, &px, 2, 2, 1, 1);
    defer a.free(one);
    try t.expectEqualSlices(u8, &.{ 128, 128, 128, 255 }, one);
    // A transparent red pixel does not tint its opaque white neighbour.
    const mix = [_]u8{ 255, 0, 0, 0, 255, 255, 255, 255 };
    const m = try shrink(a, &mix, 2, 1, 1, 1);
    defer a.free(m);
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 128 }, m);
    // Same size is a copy.
    const same = try shrink(a, &px, 2, 2, 2, 2);
    defer a.free(same);
    try t.expectEqualSlices(u8, &px, same);
    try t.expectError(error.InvalidSize, shrink(a, &px, 2, 2, 3, 3));
    try t.expectError(error.InvalidSize, shrink(a, px[0..8], 2, 2, 1, 1));
}
