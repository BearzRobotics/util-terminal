// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Applying the EXIF orientation tag to decoded pixels, so that a photo taken
//! with the camera turned is shown upright. Orientation values are those of
//! the EXIF specification (1 = upright).

const std = @import("std");
const decode = @import("decode.zig");

/// The pixels of `img` turned upright for `orientation`. For 1 and for values
/// outside 2-8 the same pixels are returned unchanged (and not copied);
/// otherwise a new buffer is made and `img` is freed. Either way the result
/// belongs to the caller, who frees it with `Decoded.deinit`.
pub fn apply(gpa: std.mem.Allocator, img: decode.Decoded, orientation: ?u16) std.mem.Allocator.Error!decode.Decoded {
    const o = orientation orelse return img;
    if (o < 2 or o > 8) return img;
    const w = img.width;
    const h = img.height;
    const swap = o >= 5;
    const dw = if (swap) h else w;
    const out = try gpa.alloc(u8, w * h * 4);
    for (0..h) |y| for (0..w) |x| {
        const dx: usize, const dy: usize = switch (o) {
            2 => .{ w - 1 - x, y },
            3 => .{ w - 1 - x, h - 1 - y },
            4 => .{ x, h - 1 - y },
            5 => .{ y, x },
            6 => .{ h - 1 - y, x },
            7 => .{ h - 1 - y, w - 1 - x },
            else => .{ y, w - 1 - x },
        };
        @memcpy(out[(dy * dw + dx) * 4 ..][0..4], img.rgba[(y * w + x) * 4 ..][0..4]);
    };
    img.deinit(gpa);
    return .{ .width = dw, .height = if (swap) w else h, .rgba = out };
}

test "each orientation puts the marked corner where the specification says" {
    const t = std.testing;
    const a = t.allocator;
    // 2 wide, 1 tall: pixel A (red) left, pixel B (green) right.
    const Case = struct { o: u16, w: usize, h: usize, first: u8 }; // first = red channel of dest pixel 0
    const cases = [_]Case{
        .{ .o = 1, .w = 2, .h = 1, .first = 255 },
        .{ .o = 2, .w = 2, .h = 1, .first = 0 },
        .{ .o = 3, .w = 2, .h = 1, .first = 0 },
        .{ .o = 4, .w = 2, .h = 1, .first = 255 },
        .{ .o = 5, .w = 1, .h = 2, .first = 255 },
        .{ .o = 6, .w = 1, .h = 2, .first = 255 }, // rotated clockwise: left pixel ends on top
        .{ .o = 7, .w = 1, .h = 2, .first = 0 },
        .{ .o = 8, .w = 1, .h = 2, .first = 0 }, // counter-clockwise: right pixel ends on top
    };
    for (cases) |c| {
        const px = try a.dupe(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255 });
        const out = try apply(a, .{ .width = 2, .height = 1, .rgba = px }, c.o);
        defer out.deinit(a);
        try t.expectEqual(c.w, out.width);
        try t.expectEqual(c.h, out.height);
        try t.expectEqual(c.first, out.rgba[0]);
    }
    const px = try a.dupe(u8, &.{ 1, 2, 3, 4 });
    const same = try apply(a, .{ .width = 1, .height = 1, .rgba = px }, 99);
    defer same.deinit(a);
    try t.expectEqual(px.ptr, same.rgba.ptr);
}
