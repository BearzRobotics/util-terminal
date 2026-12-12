// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Laying thumbnails out on one RGBA canvas (a contact sheet). Knows nothing
//! about terminals; the caller supplies the pixel space available.

const std = @import("std");

pub const Layout = struct {
    /// Edge of the square each thumbnail fits in, and the gap around it.
    thumb: u32,
    gap: u32,
    cols: u32,
    /// Rows on this sheet.
    rows: u32,

    pub fn cell(l: Layout) u32 {
        return l.thumb + l.gap;
    }
    pub fn width(l: Layout) u32 {
        return l.cols * l.cell();
    }
    pub fn height(l: Layout) u32 {
        return l.rows * l.cell();
    }
    /// Pictures one sheet holds.
    pub fn capacity(l: Layout) u32 {
        return l.cols * l.rows;
    }
};

/// A layout for up to `count` pictures in `avail_w` x `avail_h` pixels.
/// `want_cols` fixes the column count (reduced if it does not fit). Always at
/// least one cell, even when the space is smaller.
pub fn plan(avail_w: u32, avail_h: u32, thumb: u32, gap: u32, want_cols: ?u32, count: u32) Layout {
    const cell = thumb + gap;
    const fit_cols = @max(1, avail_w / cell);
    var cols = if (want_cols) |c| @min(@max(c, 1), fit_cols) else fit_cols;
    cols = @min(cols, @max(count, 1));
    const fit_rows = @max(1, avail_h / cell);
    const needed = (count + cols - 1) / cols;
    return .{ .thumb = thumb, .gap = gap, .cols = cols, .rows = @max(1, @min(fit_rows, needed)) };
}

/// Allocate a transparent canvas for `l`.
pub fn canvas(gpa: std.mem.Allocator, l: Layout) std.mem.Allocator.Error![]u8 {
    const px = try gpa.alloc(u8, @as(usize, l.width()) * l.height() * 4);
    @memset(px, 0);
    return px;
}

/// Copy a `tw` x `th` thumbnail (at most `l.thumb` each way) into the cell
/// for picture number `index` on this sheet, centred in the cell.
pub fn blit(l: Layout, px: []u8, index: u32, thumb: []const u8, tw: u32, th: u32) void {
    if (tw > l.thumb or th > l.thumb or index >= l.capacity()) return;
    if (thumb.len != @as(usize, tw) * th * 4) return;
    const cx = (index % l.cols) * l.cell() + l.gap / 2 + (l.thumb - tw) / 2;
    const cy = (index / l.cols) * l.cell() + l.gap / 2 + (l.thumb - th) / 2;
    const stride = @as(usize, l.width()) * 4;
    var y: u32 = 0;
    while (y < th) : (y += 1) {
        const dst = (@as(usize, cy + y) * stride) + @as(usize, cx) * 4;
        const src = @as(usize, y) * tw * 4;
        @memcpy(px[dst..][0 .. tw * 4], thumb[src..][0 .. tw * 4]);
    }
}

test "plan: columns from the width, rows from the count, never empty" {
    const t = std.testing;
    const l = plan(1000, 600, 100, 20, null, 30);
    try t.expectEqual(@as(u32, 8), l.cols); // 1000 / 120
    try t.expectEqual(@as(u32, 4), l.rows); // 30 pictures in 8 columns need 4 rows; 5 would fit
    // fewer pictures than columns
    const few = plan(1000, 600, 100, 20, null, 3);
    try t.expectEqual(@as(u32, 3), few.cols);
    try t.expectEqual(@as(u32, 1), few.rows);
    // a fixed column count that does not fit is reduced
    try t.expectEqual(@as(u32, 8), plan(1000, 600, 100, 20, 20, 99).cols);
    try t.expectEqual(@as(u32, 2), plan(1000, 600, 100, 20, 2, 99).cols);
    // too small a space still gives one cell
    const tiny = plan(10, 10, 100, 20, null, 5);
    try t.expectEqual(@as(u32, 1), tiny.cols);
    try t.expectEqual(@as(u32, 1), tiny.rows);
    try t.expectEqual(@as(u32, 1), plan(10, 10, 100, 20, null, 0).capacity());
}

test "blit centres a small thumbnail and ignores a wrong size" {
    const t = std.testing;
    const a = t.allocator;
    const l: Layout = .{ .thumb = 4, .gap = 2, .cols = 2, .rows = 1 };
    const px = try canvas(a, l);
    defer a.free(px);
    try t.expectEqual(@as(usize, 12 * 6 * 4), px.len);
    const one = [_]u8{ 9, 9, 9, 255 };
    blit(l, px, 1, &one, 1, 1);
    // cell 1 starts at x = 6, +1 gap half, +(4-1)/2 = 1 -> x 8; y = 1 + 1 = 2.
    const at = (2 * 12 + 8) * 4;
    try t.expectEqualSlices(u8, &one, px[at..][0..4]);
    const before = try a.dupe(u8, px);
    defer a.free(before);
    blit(l, px, 5, &one, 1, 1); // index out of range: nothing happens
    try t.expectEqualSlices(u8, before, px);
    blit(l, px, 0, one[0..3], 1, 1); // wrong length: nothing happens
    try t.expectEqualSlices(u8, before, px);
}
