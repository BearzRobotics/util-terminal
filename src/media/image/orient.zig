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

test "each orientation puts every pixel where the specification says" {
    const t = std.testing;
    const a = t.allocator;
    // 3 wide, 2 tall, numbered 123 / 456 in the red channel.
    const Case = struct { o: u16, w: usize, want: []const u8 };
    const cases = [_]Case{
        .{ .o = 1, .w = 3, .want = "123456" },
        .{ .o = 2, .w = 3, .want = "321654" },
        .{ .o = 3, .w = 3, .want = "654321" },
        .{ .o = 4, .w = 3, .want = "456123" },
        .{ .o = 5, .w = 2, .want = "142536" },
        .{ .o = 6, .w = 2, .want = "415263" },
        .{ .o = 7, .w = 2, .want = "635241" },
        .{ .o = 8, .w = 2, .want = "362514" },
    };
    for (cases) |c| {
        const px = try a.alloc(u8, 24);
        @memset(px, 255);
        for (0..6) |i| px[i * 4] = '1' + @as(u8, @intCast(i));
        const out = try apply(a, .{ .width = 3, .height = 2, .rgba = px }, c.o);
        defer out.deinit(a);
        try t.expectEqual(c.w, out.width);
        try t.expectEqual(6 / c.w, out.height);
        var got: [6]u8 = undefined;
        for (&got, 0..) |*g, i| g.* = out.rgba[i * 4];
        try t.expectEqualStrings(c.want, &got);
    }
    const px = try a.dupe(u8, &.{ 1, 2, 3, 4 });
    const same = try apply(a, .{ .width = 1, .height = 1, .rgba = px }, 99);
    defer same.deinit(a);
    try t.expectEqual(px.ptr, same.rgba.ptr);
}
