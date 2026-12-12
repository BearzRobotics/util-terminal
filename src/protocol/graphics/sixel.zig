// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Sixel encoding (DEC STD 070). The picture's colours are reduced to at most
//! 256 by median cut, with Floyd-Steinberg dithering; transparent pixels are
//! left unpainted.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Error = Io.Writer.Error || Allocator.Error;

const max_colors = 256;
/// Histogram cells: 5 bits a channel.
const bins = 1 << 15;
const transparent: u16 = max_colors;

fn bin(r: u8, g: u8, b: u8) usize {
    return (@as(usize, r >> 3) << 10) | (@as(usize, g >> 3) << 5) | (b >> 3);
}

fn channel(index: usize, c: usize) u8 {
    return @intCast((index >> @intCast(10 - 5 * c)) & 31);
}

const Box = struct {
    start: usize,
    end: usize,
    pixels: u64,
    /// The channel with the widest spread, and how wide.
    channel: usize = 0,
    spread: u8 = 0,

    fn measure(box: *Box, used: []const u16, count: []const u32) void {
        var low = [3]u8{ 31, 31, 31 };
        var high = [3]u8{ 0, 0, 0 };
        box.pixels = 0;
        for (used[box.start..box.end]) |i| {
            box.pixels += count[i];
            for (0..3) |c| {
                low[c] = @min(low[c], channel(i, c));
                high[c] = @max(high[c], channel(i, c));
            }
        }
        box.spread = 0;
        for (0..3) |c| if (high[c] - low[c] >= box.spread) {
            box.spread = high[c] - low[c];
            box.channel = c;
        };
    }
};

const Palette = struct {
    colors: [max_colors][3]u8,
    len: usize,
};

/// Median cut over the histogram: split the box that holds the most pixels
/// times spread until there are enough, then average each.
fn choose(gpa: Allocator, rgba: []const u8) Allocator.Error!Palette {
    const count = try gpa.alloc(u32, bins);
    defer gpa.free(count);
    @memset(count, 0);
    var i: usize = 0;
    while (i < rgba.len) : (i += 4) {
        if (rgba[i + 3] >= 128) count[bin(rgba[i], rgba[i + 1], rgba[i + 2])] +|= 1;
    }
    var used: std.ArrayList(u16) = .empty;
    defer used.deinit(gpa);
    for (count, 0..) |n, index| if (n > 0) try used.append(gpa, @intCast(index));

    var boxes: [max_colors]Box = undefined;
    var len: usize = 0;
    if (used.items.len > 0) {
        boxes[0] = .{ .start = 0, .end = used.items.len, .pixels = 0 };
        boxes[0].measure(used.items, count);
        len = 1;
    }
    while (len < max_colors) {
        var best: ?usize = null;
        var score: u64 = 0;
        for (boxes[0..len], 0..) |box, n| {
            const s = box.pixels * box.spread;
            if (s > score) {
                score = s;
                best = n;
            }
        }
        const at = best orelse break;
        const box = boxes[at];
        std.mem.sort(u16, used.items[box.start..box.end], box.channel, struct {
            fn less(c: usize, a: u16, b: u16) bool {
                return channel(a, c) < channel(b, c);
            }
        }.less);
        var half: u64 = 0;
        var cut = box.start;
        while (cut < box.end - 1) : (cut += 1) {
            half += count[used.items[cut]];
            if (half * 2 >= box.pixels) break;
        }
        const middle = @min(cut + 1, box.end - 1);
        boxes[at] = .{ .start = box.start, .end = middle, .pixels = 0 };
        boxes[at].measure(used.items, count);
        boxes[len] = .{ .start = middle, .end = box.end, .pixels = 0 };
        boxes[len].measure(used.items, count);
        len += 1;
    }

    var palette: Palette = .{ .colors = undefined, .len = len };
    for (boxes[0..len], 0..) |box, n| {
        var sum = [3]u64{ 0, 0, 0 };
        for (used.items[box.start..box.end]) |index| {
            for (0..3) |c| {
                const v: u64 = channel(index, c);
                sum[c] += ((v << 3) | (v >> 2)) * count[index];
            }
        }
        for (0..3) |c| palette.colors[n][c] = @intCast(sum[c] / @max(1, box.pixels));
    }
    return palette;
}

/// One palette index a pixel, dithered; `transparent` where nothing is drawn.
fn map(gpa: Allocator, rgba: []const u8, width: usize, height: usize, palette: *const Palette, out: []u16) Allocator.Error!void {
    // The nearest palette entry of each histogram cell, found when first wanted.
    const cache = try gpa.alloc(u16, bins);
    defer gpa.free(cache);
    @memset(cache, transparent);
    // Error carried to the next row, in sixteenths; one spare column each side.
    const rows = try gpa.alloc([3]i32, (width + 2) * 2);
    defer gpa.free(rows);
    @memset(rows, .{ 0, 0, 0 });
    var here = rows[0 .. width + 2];
    var below = rows[width + 2 ..];
    for (0..height) |y| {
        for (0..width) |x| {
            const at = (y * width + x) * 4;
            if (rgba[at + 3] < 128) {
                out[y * width + x] = transparent;
                continue;
            }
            var want: [3]u8 = undefined;
            for (0..3) |c| want[c] = @intCast(std.math.clamp(@as(i32, rgba[at + c]) + @divTrunc(here[x + 1][c], 16), 0, 255));
            const key = bin(want[0], want[1], want[2]);
            if (cache[key] == transparent) {
                var best: u32 = std.math.maxInt(u32);
                for (palette.colors[0..palette.len], 0..) |p, n| {
                    var d: u32 = 0;
                    for (0..3) |c| {
                        const e: i32 = @as(i32, want[c]) - p[c];
                        d += @intCast(e * e);
                    }
                    if (d < best) {
                        best = d;
                        cache[key] = @intCast(n);
                    }
                }
            }
            const chosen = cache[key];
            out[y * width + x] = chosen;
            for (0..3) |c| {
                const e = @as(i32, want[c]) - palette.colors[chosen][c];
                here[x + 2][c] += e * 7;
                below[x][c] += e * 3;
                below[x + 1][c] += e * 5;
                below[x + 2][c] += e;
            }
        }
        std.mem.swap([][3]i32, &here, &below);
        @memset(below, .{ 0, 0, 0 });
    }
}

fn run(w: *Io.Writer, char: u8, n: usize) Io.Writer.Error!void {
    if (n > 3) {
        try w.print("!{d}{c}", .{ n, char });
    } else for (0..n) |_| try w.writeByte(char);
}

/// Write `rgba` (`width` by `height`) as one sixel picture at the cursor.
/// `rgba.len` must be `width * height * 4`.
pub fn write(gpa: Allocator, w: *Io.Writer, rgba: []const u8, width: u32, height: u32) Error!void {
    const palette = try choose(gpa, rgba);
    const indices = try gpa.alloc(u16, @as(usize, width) * height);
    defer gpa.free(indices);
    try map(gpa, rgba, width, height, &palette, indices);

    // P2 = 1: pixels not painted stay as they were.
    try w.print("\x1bP0;1;0q\"1;1;{d};{d}", .{ width, height });
    for (palette.colors[0..palette.len], 0..) |c, n| {
        try w.print("#{d};2;{d};{d};{d}", .{ n, percent(c[0]), percent(c[1]), percent(c[2]) });
    }
    // For each band of six rows: which colours occur, then a pass for each.
    const line = try gpa.alloc(u8, width);
    defer gpa.free(line);
    var y: usize = 0;
    while (y < height) : (y += 6) {
        const rows = @min(6, height - y);
        var present: [max_colors]bool = @splat(false);
        for (indices[y * width ..][0 .. rows * width]) |c| if (c != transparent) {
            present[c] = true;
        };
        var first = true;
        for (present, 0..) |there, color| {
            if (!there) continue;
            if (!first) try w.writeByte('$');
            first = false;
            try w.print("#{d}", .{color});
            @memset(line, 0);
            for (0..rows) |row| {
                for (indices[(y + row) * width ..][0..width], line) |c, *bits| {
                    if (c == color) bits.* |= @as(u8, 1) << @intCast(row);
                }
            }
            // Nothing need be said about blank cells at the end.
            var end: usize = width;
            while (end > 0 and line[end - 1] == 0) end -= 1;
            var x: usize = 0;
            while (x < end) {
                var n: usize = 1;
                while (x + n < end and line[x + n] == line[x]) n += 1;
                try run(w, '?' + line[x], n);
                x += n;
            }
        }
        if (y + 6 < height) try w.writeByte('-');
    }
    try w.writeAll("\x1b\\");
}

fn percent(v: u8) u32 {
    return (@as(u32, v) * 100 + 127) / 255;
}

test "a small picture in two colours" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    // Five red columns, then a transparent one.
    var rgba: [6 * 4]u8 = @splat(0);
    for (0..5) |x| rgba[x * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
    try write(t.allocator, &out.writer, &rgba, 6, 1);
    try t.expectEqualStrings("\x1bP0;1;0q\"1;1;6;1#0;2;100;0;0#0!5@\x1b\\", out.written());
}

test "nothing opaque makes an empty picture" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const rgba: [4 * 7]u8 = @splat(0);
    try write(t.allocator, &out.writer, &rgba, 1, 7);
    try t.expectEqualStrings("\x1bP0;1;0q\"1;1;1;7-\x1b\\", out.written());
}

test "many colours are cut down to the palette" {
    const t = std.testing;
    const side = 64;
    const rgba = try t.allocator.alloc(u8, side * side * 4);
    defer t.allocator.free(rgba);
    for (0..side * side) |i| rgba[i * 4 ..][0..4].* = .{ @intCast(i % side * 4), @intCast(i / side * 4), 128, 255 };
    const palette = try choose(t.allocator, rgba);
    try t.expectEqual(@as(usize, max_colors), palette.len);
    // The entries differ, and each is a colour of the picture's kind (every
    // pixel has blue 128).
    var distinct: usize = 0;
    for (palette.colors[0..palette.len], 0..) |c, i| {
        for (palette.colors[0..i]) |d| {
            if (std.mem.eql(u8, &c, &d)) break;
        } else distinct += 1;
        try t.expect(@abs(@as(i32, c[2]) - 128) <= 8);
    }
    try t.expect(distinct > max_colors / 2);
}
