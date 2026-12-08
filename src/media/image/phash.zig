// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A 64-bit perceptual hash ("difference hash") for finding near-duplicate
//! pictures: the picture is shrunk to 9 x 8 grey pixels and each bit says
//! whether a pixel is darker than its right-hand neighbour. Re-encoded,
//! resized or lightly edited copies differ in few bits.

const std = @import("std");
const scale = @import("scale.zig");

pub const Hash = u64;

/// Hash of `rgba` (`w` x `h`, straight alpha, composited on white).
pub fn dhash(gpa: std.mem.Allocator, rgba: []const u8, w: u32, h: u32) scale.Error!Hash {
    // Pictures smaller than 9 x 8 are enlarged by repetition first.
    var small: [9 * 8 * 4]u8 = undefined;
    if (w >= 9 and h >= 8) {
        const s = try scale.shrink(gpa, rgba, w, h, 9, 8);
        defer gpa.free(s);
        @memcpy(&small, s);
    } else {
        if (w == 0 or h == 0 or rgba.len != @as(usize, w) * h * 4) return error.InvalidSize;
        for (0..8) |y| for (0..9) |x| {
            const sx = x * w / 9;
            const sy = y * h / 8;
            @memcpy(small[(y * 9 + x) * 4 ..][0..4], rgba[(sy * w + sx) * 4 ..][0..4]);
        };
    }
    var grey: [9 * 8]u32 = undefined;
    for (&grey, 0..) |*g, i| {
        const p = small[i * 4 ..][0..4];
        const a: u32 = p[3];
        // Rec. 601 luma with alpha composited on white, scaled by 255 * 1000.
        const luma: u32 = 299 * @as(u32, p[0]) + 587 * @as(u32, p[1]) + 114 * @as(u32, p[2]);
        g.* = (luma * a + 255 * 1000 * (255 - a)) / 255;
    }
    var hash: Hash = 0;
    for (0..8) |y| for (0..8) |x| {
        hash <<= 1;
        if (grey[y * 9 + x] < grey[y * 9 + x + 1]) hash |= 1;
    };
    return hash;
}

pub fn distance(a: Hash, b: Hash) u7 {
    return @popCount(a ^ b);
}

test "a gradient hashes the same at any size; a different picture does not" {
    const t = std.testing;
    const a = t.allocator;
    const mk = struct {
        fn f(al: std.mem.Allocator, w: u32, h: u32, flip: bool) ![]u8 {
            const px = try al.alloc(u8, w * h * 4);
            for (0..h) |y| for (0..w) |x| {
                const v: u8 = @intCast((if (flip) w - 1 - x else x) * 255 / (w - 1));
                const i = (y * w + x) * 4;
                px[i] = v;
                px[i + 1] = v;
                px[i + 2] = v;
                px[i + 3] = 255;
            };
            return px;
        }
    }.f;
    const big = try mk(a, 90, 80, false);
    defer a.free(big);
    const mid = try mk(a, 45, 40, false);
    defer a.free(mid);
    const flipped = try mk(a, 90, 80, true);
    defer a.free(flipped);
    const hb = try dhash(a, big, 90, 80);
    const hm = try dhash(a, mid, 45, 40);
    const hf = try dhash(a, flipped, 90, 80);
    try t.expect(distance(hb, hm) <= 2);
    try t.expect(distance(hb, hf) >= 32);
}

test "tiny and invalid pictures" {
    const t = std.testing;
    const px = [_]u8{ 10, 20, 30, 255 };
    _ = try dhash(t.allocator, &px, 1, 1);
    try t.expectError(error.InvalidSize, dhash(t.allocator, px[0..3], 1, 1));
    try t.expectEqual(@as(u7, 3), distance(0b1011, 0));
}
