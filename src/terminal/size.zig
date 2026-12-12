// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Terminal size in cells and, when the terminal reports it, in pixels, and
//! the arithmetic for fitting a picture into it.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const Size = struct {
    cols: u32,
    rows: u32,
    /// Cell size in pixels.
    cell_width: u32,
    cell_height: u32,
    /// False when the terminal did not report pixel sizes and the cell size
    /// below is `default_cell_*`, a guess.
    cell_known: bool,
};

/// Used when the terminal reports no pixel size (TIOCGWINSZ may leave it 0).
pub const default_cell_width: u32 = 9;
pub const default_cell_height: u32 = 18;

/// Ask the terminal behind `file` for its size; null if it is not a terminal,
/// reports zero cells, or the platform has no TIOCGWINSZ. Linux only for now.
pub fn query(file: Io.File) ?Size {
    if (comptime builtin.os.tag != .linux) return null;
    var ws: std.posix.winsize = undefined;
    const rc = std.os.linux.ioctl(file.handle, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws));
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return fromWinsize(ws.col, ws.row, ws.xpixel, ws.ypixel);
}

pub fn fromWinsize(cols: u16, rows: u16, xpixel: u16, ypixel: u16) ?Size {
    if (cols == 0 or rows == 0) return null;
    const known = xpixel >= cols and ypixel >= rows;
    return .{
        .cols = cols,
        .rows = rows,
        .cell_width = if (known) xpixel / cols else default_cell_width,
        .cell_height = if (known) ypixel / rows else default_cell_height,
        .cell_known = known,
    };
}

pub const Cells = struct { cols: u32, rows: u32 };

/// The display size in cells that fits a `width` x `height` pixel picture into
/// the terminal, or null if it already fits at its natural size. The picture
/// is only ever shrunk, never enlarged, and keeps its aspect ratio (within
/// cell rounding). One row is kept free for the cursor line.
pub fn fit(term: Size, width: u32, height: u32) ?Cells {
    if (width == 0 or height == 0) return null;
    const avail_cols: u64 = term.cols;
    const avail_rows: u64 = @max(term.rows, 2) - 1;
    const w_cells: u64 = divCeil(width, term.cell_width);
    const h_cells: u64 = divCeil(height, term.cell_height);
    if (w_cells <= avail_cols and h_cells <= avail_rows) return null;
    // Limited by width when the picture is relatively wider than the area.
    if (w_cells * avail_rows > h_cells * avail_cols) {
        return .{ .cols = @intCast(avail_cols), .rows = @intCast(@max(1, h_cells * avail_cols / w_cells)) };
    }
    return .{ .cols = @intCast(@max(1, w_cells * avail_rows / h_cells)), .rows = @intCast(avail_rows) };
}

/// What to tell the terminal about a placement: one side, or both.
pub const Side = struct { columns: ?u32 = null, rows: ?u32 = null };

/// For a `width` x `height` picture to be shown within `box`: only the side
/// that limits it, so that the terminal keeps the proportions instead of
/// stretching the picture to whole cells both ways. The picture stays inside
/// the box. With a guessed cell size that cannot be promised, so both sides
/// are given.
pub fn oneSide(width: u32, height: u32, box: Cells, cell_width: u32, cell_height: u32, cell_known: bool) Side {
    if (!cell_known) return .{ .columns = box.cols, .rows = box.rows };
    const tall = @as(u64, height) * box.cols * cell_width > @as(u64, width) * box.rows * cell_height;
    return if (tall) .{ .rows = box.rows } else .{ .columns = box.cols };
}

/// A fully specified display size in cells for a `width` x `height` pixel
/// picture, given the requested `cols` and/or `rows` (either may be null; both
/// null means natural size). A missing dimension follows the aspect ratio.
/// Both come back at least 1.
pub fn fillCells(term: Size, width: u32, height: u32, cols: ?u32, rows: ?u32) Cells {
    const w: u64 = @max(width, 1);
    const h: u64 = @max(height, 1);
    var c: u64 = undefined;
    var r: u64 = undefined;
    if (cols != null and rows != null) {
        c = cols.?;
        r = rows.?;
    } else if (cols) |cc| {
        c = cc;
        r = divCeil64(h * cc * term.cell_width, w * term.cell_height);
    } else if (rows) |rr| {
        r = rr;
        c = divCeil64(w * rr * term.cell_height, h * term.cell_width);
    } else {
        c = divCeil(width, term.cell_width);
        r = divCeil(height, term.cell_height);
    }
    const most = std.math.maxInt(u32);
    return .{ .cols = @intCast(std.math.clamp(c, 1, most)), .rows = @intCast(std.math.clamp(r, 1, most)) };
}

fn divCeil64(a: u64, b: u64) u64 {
    return (a + b - 1) / b;
}

fn divCeil(a: u32, b: u32) u64 {
    return (@as(u64, a) + b - 1) / b;
}

test "winsize with and without pixel sizes" {
    const t = std.testing;
    const a = fromWinsize(100, 50, 1000, 1000).?;
    try t.expectEqual(@as(u32, 10), a.cell_width);
    try t.expectEqual(@as(u32, 20), a.cell_height);
    try t.expect(a.cell_known);
    const b = fromWinsize(80, 24, 0, 0).?;
    try t.expectEqual(default_cell_width, b.cell_width);
    try t.expect(!b.cell_known);
    try t.expect(fromWinsize(0, 24, 0, 0) == null);
    try t.expect(!fromWinsize(80, 24, 5, 5).?.cell_known); // implausible pixel size ignored
}

const term_100x50 = Size{ .cols = 100, .rows = 50, .cell_width = 10, .cell_height = 20, .cell_known = true };

test "a picture that fits is left alone" {
    try std.testing.expect(fit(term_100x50, 800, 600) == null); // 80x30 cells
    try std.testing.expect(fit(term_100x50, 1000, 980) == null); // 100x49 cells: exactly the area
}

test "too wide: width-limited, aspect kept" {
    const c = fit(term_100x50, 4000, 1000).?; // 400x50 cells
    try std.testing.expectEqual(@as(u32, 100), c.cols);
    try std.testing.expectEqual(@as(u32, 12), c.rows); // 50*100/400
}

test "too tall: height-limited, aspect kept, one row left free" {
    const c = fit(term_100x50, 1000, 8000).?; // 100x400 cells
    try std.testing.expectEqual(@as(u32, 12), c.cols); // 100*49/400
    try std.testing.expectEqual(@as(u32, 49), c.rows);
}

test "huge in both directions never yields zero" {
    const c = fit(term_100x50, 1_000_000, 1).?;
    try std.testing.expect(c.cols >= 1 and c.rows >= 1);
    const d = fit(.{ .cols = 1, .rows = 1, .cell_width = 10, .cell_height = 20, .cell_known = true }, 5000, 5000).?;
    try std.testing.expect(d.cols >= 1 and d.rows >= 1);
}

test "degenerate sizes are ignored" {
    try std.testing.expect(fit(term_100x50, 0, 100) == null);
}

test "fillCells: natural, one dimension given, both given" {
    const t = std.testing;
    // 10x20 px cells; a 400x200 px picture is 40x10 cells.
    const n = fillCells(term_100x50, 400, 200, null, null);
    try t.expectEqual(@as(u32, 40), n.cols);
    try t.expectEqual(@as(u32, 10), n.rows);
    const by_cols = fillCells(term_100x50, 400, 200, 20, null); // half the width: 200x100 px: 20x5
    try t.expectEqual(@as(u32, 20), by_cols.cols);
    try t.expectEqual(@as(u32, 5), by_cols.rows);
    const by_rows = fillCells(term_100x50, 400, 200, null, 20); // 20 rows = 400 px high: 800 px wide: 80 cols
    try t.expectEqual(@as(u32, 80), by_rows.cols);
    try t.expectEqual(@as(u32, 20), by_rows.rows);
    const both = fillCells(term_100x50, 400, 200, 7, 3);
    try t.expectEqual(@as(u32, 7), both.cols);
    try t.expectEqual(@as(u32, 3), both.rows);
}

test "one side keeps a picture's proportions inside its box" {
    const t = std.testing;
    // A square in 7x4 cells of 9x21 pixels (63x84): the width limits it.
    try t.expectEqual(Side{ .columns = 7 }, oneSide(32, 32, .{ .cols = 7, .rows = 4 }, 9, 21, true));
    // In 8x4 cells (72x84) of the same: still the width; in 12x4, the height.
    try t.expectEqual(Side{ .rows = 4 }, oneSide(32, 32, .{ .cols = 12, .rows = 4 }, 9, 21, true));
    try t.expectEqual(Side{ .columns = 7, .rows = 4 }, oneSide(32, 32, .{ .cols = 7, .rows = 4 }, 9, 18, false));
}

test "fillCells never returns zero" {
    const c = fillCells(term_100x50, 1, 1, null, null);
    try std.testing.expect(c.cols >= 1 and c.rows >= 1);
    const d = fillCells(term_100x50, 1, 100000, 1, null);
    try std.testing.expect(d.cols >= 1 and d.rows >= 1);
}
