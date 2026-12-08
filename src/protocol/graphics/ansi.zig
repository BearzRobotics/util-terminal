// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Pictures made of characters, for terminals with no graphics protocol: each
//! cell shows two pixels, one above the other, as a half block in two colours.

const std = @import("std");
const Io = std.Io;

pub const Colors = enum {
    /// 24-bit colour (SGR 38;2).
    truecolor,
    /// The 256-colour palette (SGR 38;5).
    palette,
};

const upper = "\u{2580}";
const lower = "\u{2584}";

/// The nearest entry of the 256-colour palette's cube or grey ramp.
pub fn nearest256(r: u8, g: u8, b: u8) u8 {
    const steps = [_]u8{ 0, 95, 135, 175, 215, 255 };
    const index = struct {
        fn of(v: u8) u8 {
            if (v < 48) return 0;
            if (v < 115) return 1;
            return (v - 35) / 40;
        }
    };
    const ri = index.of(r);
    const gi = index.of(g);
    const bi = index.of(b);
    const average = (@as(u32, r) + g + b) / 3;
    const grey_step: u8 = if (average > 238) 23 else @intCast((average -| 3) / 10);
    const grey: u8 = 8 + grey_step * 10;
    const cube_error = square(r, steps[ri]) + square(g, steps[gi]) + square(b, steps[bi]);
    const grey_error = square(r, grey) + square(g, grey) + square(b, grey);
    return if (grey_error < cube_error) 232 + grey_step else 16 + 36 * ri + 6 * gi + bi;
}

fn square(a: u8, b: u8) u32 {
    const d: i32 = @as(i32, a) - b;
    return @intCast(d * d);
}

const Color = struct {
    r: u8,
    g: u8,
    b: u8,

    fn write(c: Color, w: *Io.Writer, colors: Colors, layer: u8) Io.Writer.Error!void {
        switch (colors) {
            .truecolor => try w.print("\x1b[{d}8;2;{d};{d};{d}m", .{ layer, c.r, c.g, c.b }),
            .palette => try w.print("\x1b[{d}8;5;{d}m", .{ layer, nearest256(c.r, c.g, c.b) }),
        }
    }
};

/// The pixel's colour, or null where it is more transparent than not.
fn pixel(rgba: []const u8, at: usize) ?Color {
    if (rgba[at * 4 + 3] < 128) return null;
    return .{ .r = rgba[at * 4], .g = rgba[at * 4 + 1], .b = rgba[at * 4 + 2] };
}

/// Write `rgba`, `width` by `height` pixels, as `width` columns and half as
/// many rows. Rows after the first start in column `column` (from 0). No
/// newline follows the last row. `rgba.len` must be `width * height * 4`.
pub fn write(w: *Io.Writer, rgba: []const u8, width: u32, height: u32, colors: Colors, column: u32) Io.Writer.Error!void {
    var y: u32 = 0;
    while (y < height) : (y += 2) {
        if (y > 0) try w.print("\n\x1b[{d}G", .{column + 1});
        var fg: ?Color = null;
        var bg: ?Color = null;
        for (0..width) |x| {
            const top = pixel(rgba, @as(usize, y) * width + x);
            const bottom = if (y + 1 < height) pixel(rgba, @as(usize, y + 1) * width + x) else null;
            // A transparent half takes the terminal's own background.
            const front = top orelse bottom;
            const back = if (top != null) bottom else null;
            if (back == null and bg != null) {
                try w.writeAll("\x1b[49m");
                bg = null;
            }
            if (back) |c| if (bg == null or !std.meta.eql(bg.?, c)) {
                try c.write(w, colors, 4);
                bg = c;
            };
            if (front) |c| {
                if (fg == null or !std.meta.eql(fg.?, c)) {
                    try c.write(w, colors, 3);
                    fg = c;
                }
                try w.writeAll(if (top != null) upper else lower);
            } else try w.writeByte(' ');
        }
        try w.writeAll("\x1b[0m");
    }
}

test "two pixels to a cell, with transparency left to the terminal" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    // Columns: red over blue; nothing over green; nothing at all.
    const rgba = [_]u8{ 255, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 0, 0, 255, 255, 0, 255, 0, 255, 0, 0, 0, 0 };
    try write(&out.writer, &rgba, 3, 2, .truecolor, 0);
    try t.expectEqualStrings("\x1b[48;2;0;0;255m\x1b[38;2;255;0;0m\u{2580}\x1b[49m\x1b[38;2;0;255;0m\u{2584} \x1b[0m", out.written());
}

test "rows go to the column asked for" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const rgba: [16]u8 = @splat(255);
    try write(&out.writer, &rgba, 1, 4, .palette, 7);
    try t.expect(std.mem.indexOf(u8, out.written(), "\n\x1b[8G") != null);
}

test "palette colours" {
    const t = std.testing;
    try t.expectEqual(@as(u8, 16), nearest256(0, 0, 0));
    try t.expectEqual(@as(u8, 231), nearest256(255, 255, 255));
    try t.expectEqual(@as(u8, 196), nearest256(255, 0, 0));
    try t.expectEqual(@as(u8, 244), nearest256(128, 128, 128));
}
