// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A grid of cells that a full-screen program draws into, then writes out
//! whole. Overlapping things (menus, dialogs) are just drawn later. Text drawn
//! here cannot inject control sequences: control characters become `?`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// `page` has the terminal's default background, so that a picture placed
/// under the text shows through it.
pub const Style = enum { text, bar, bar_key, selected, dialog, field, highlight, status, dim, page };

/// SGR parameters of each style: with colour, and without (`NO_COLOR`).
fn sgr(style: Style, colour: bool) []const u8 {
    if (!colour) return switch (style) {
        .text, .dialog, .page => "0",
        .bar, .status, .selected, .highlight => "0;7",
        .bar_key => "0;7;4",
        .field => "0;4",
        .dim => "0;2",
    };
    // The look of MS-DOS Edit: grey bars, a blue page. The near-black is not
    // plain black, which a terminal with a black background treats as no
    // background, letting a picture underneath show through.
    return switch (style) {
        .text => "0;37;44",
        .bar => "0;30;47",
        .bar_key => "0;31;47",
        .selected => "0;37;48;5;232",
        .dialog => "0;30;47",
        .field => "0;37;48;5;232",
        .highlight => "0;30;43",
        .status => "0;30;46",
        .dim => "0;36;44",
        .page => "0",
    };
}

pub const Cell = struct {
    /// 0 marks the second cell of a wide character.
    ch: u21 = ' ',
    style: Style = .text,
};

/// Cells a character takes: 0, 1 or 2. A short table of the East Asian wide
/// and emoji blocks and of the common zero-width marks, not the full Unicode
/// data.
pub fn width(cp: u21) u2 {
    return switch (cp) {
        0x0300...0x036F, 0x200B...0x200F, 0x20D0...0x20FF, 0xFE00...0xFE0F, 0xFE20...0xFE2F => 0,
        0x1100...0x115F, 0x2E80...0x303E, 0x3041...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFD => 2,
        else => 1,
    };
}

/// A block of cells.
pub const Rect = struct { x: usize, y: usize, cols: usize, rows: usize };

pub const Screen = struct {
    cols: usize = 0,
    rows: usize = 0,
    cells: []Cell = &.{},

    /// The blocks of `area` whose cells still have `style`, which is what is
    /// left of something drawn there first and partly covered since. Rows with
    /// the same run are joined. Blocks beyond the room in `out` are left out.
    pub fn blocks(s: *const Screen, area: Rect, style: Style, out: []Rect) []Rect {
        var n: usize = 0;
        var y = area.y;
        while (y < @min(area.y + area.rows, s.rows)) : (y += 1) {
            const end = @min(area.x + area.cols, s.cols);
            var x = area.x;
            while (x < end) {
                if (s.cells[y * s.cols + x].style != style) {
                    x += 1;
                    continue;
                }
                const from = x;
                while (x < end and s.cells[y * s.cols + x].style == style) x += 1;
                for (out[0..n]) |*r| {
                    if (r.x == from and r.cols == x - from and r.y + r.rows == y) {
                        r.rows += 1;
                        break;
                    }
                } else if (n < out.len) {
                    out[n] = .{ .x = from, .y = y, .cols = x - from, .rows = 1 };
                    n += 1;
                }
            }
        }
        return out[0..n];
    }

    pub fn resize(s: *Screen, gpa: Allocator, cols: usize, rows: usize) Allocator.Error!void {
        const cells = try gpa.alloc(Cell, cols * rows);
        gpa.free(s.cells);
        s.* = .{ .cols = cols, .rows = rows, .cells = cells };
    }

    pub fn deinit(s: *Screen, gpa: Allocator) void {
        gpa.free(s.cells);
    }

    pub fn fill(s: *Screen, x: usize, y: usize, w: usize, h: usize, ch: u21, style: Style) void {
        if (x >= s.cols or y >= s.rows) return;
        for (y..@min(s.rows, y +| h)) |row| {
            for (x..@min(s.cols, x +| w)) |col| s.cells[row * s.cols + col] = .{ .ch = ch, .style = style };
        }
    }

    pub fn put(s: *Screen, x: usize, y: usize, ch: u21, style: Style) void {
        if (x < s.cols and y < s.rows) s.cells[y * s.cols + x] = .{ .ch = ch, .style = style };
    }

    /// Draw `str` from (x, y) in at most `max` cells, after skipping its first
    /// `skip` cells. Returns the cells used.
    pub fn text(s: *Screen, x: usize, y: usize, max: usize, str: []const u8, style: Style, skip: usize) usize {
        var column: usize = 0; // cells of `str` passed
        var used: usize = 0;
        var it: std.unicode.Utf8Iterator = .{ .bytes = str, .i = 0 };
        while (it.i < str.len) {
            const n = std.unicode.utf8ByteSequenceLength(str[it.i]) catch 1;
            var cp: u21 = '?';
            if (it.i + n <= str.len) {
                if (std.unicode.utf8Decode(str[it.i..][0..n])) |d| {
                    cp = d;
                    it.i += n;
                } else |_| it.i += 1;
            } else it.i += 1;
            if (cp == '\t') cp = ' ';
            if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) cp = '?';
            const w: usize = width(cp);
            if (w == 0) continue;
            if (column < skip) {
                column += w;
                continue;
            }
            if (used + w > max) break;
            s.put(x + used, y, cp, style);
            if (w == 2) s.put(x + used + 1, y, 0, style);
            used += w;
        }
        return used;
    }

    /// A box with a double border and a centred title; the inside is cleared.
    pub fn box(s: *Screen, x: usize, y: usize, w: usize, h: usize, title: []const u8, style: Style) void {
        if (w < 2 or h < 2) return;
        s.fill(x, y, w, h, ' ', style);
        s.fill(x + 1, y, w - 2, 1, '═', style);
        s.fill(x + 1, y + h - 1, w - 2, 1, '═', style);
        s.fill(x, y + 1, 1, h - 2, '║', style);
        s.fill(x + w - 1, y + 1, 1, h - 2, '║', style);
        s.put(x, y, '╔', style);
        s.put(x + w - 1, y, '╗', style);
        s.put(x, y + h - 1, '╚', style);
        s.put(x + w - 1, y + h - 1, '╝', style);
        if (title.len > 0 and w > 6) {
            const n = @min(title.len, w - 6);
            const at = x + (w - n - 2) / 2;
            s.put(at, y, ' ', style);
            const used = s.text(at + 1, y, n, title, style, 0);
            s.put(at + 1 + used, y, ' ', style);
        }
    }

    /// Write every cell. The cursor is left where it ends up; hide it.
    pub fn write(s: *const Screen, w: *Io.Writer, colour: bool) Io.Writer.Error!void {
        for (0..s.rows) |row| {
            try w.print("\x1b[{d};1H", .{row + 1});
            var current: ?Style = null;
            const line = s.cells[row * s.cols ..][0..s.cols];
            var wide = false; // the cell before holds a two-column character
            for (line, 0..) |c, x| {
                // A later draw can cover one half of a wide character; the
                // other half is then a blank, so the row keeps its columns.
                var ch = c.ch;
                if (ch == 0) {
                    if (wide) {
                        wide = false;
                        continue;
                    }
                    ch = ' ';
                }
                wide = width(ch) == 2;
                if (wide and (x + 1 >= line.len or line[x + 1].ch != 0)) {
                    wide = false;
                    ch = ' ';
                }
                if (current != c.style) {
                    try w.print("\x1b[{s}m", .{sgr(c.style, colour)});
                    current = c.style;
                }
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(ch, &buf) catch continue;
                try w.writeAll(buf[0..n]);
            }
        }
        try w.writeAll("\x1b[0m");
    }
};

test "text is clipped, skipped, sanitised and counts wide characters" {
    const t = std.testing;
    var s: Screen = .{};
    try s.resize(t.allocator, 10, 1);
    defer s.deinit(t.allocator);
    s.fill(0, 0, 10, 1, ' ', .text);
    try t.expectEqual(@as(usize, 4), s.text(0, 0, 4, "ab\x1bcdef", .text, 0));
    try t.expectEqual(@as(u21, '?'), s.cells[2].ch);
    try t.expectEqual(@as(usize, 3), s.text(0, 0, 3, "中x", .text, 0));
    try t.expectEqual(@as(u21, 0), s.cells[1].ch);
    try t.expectEqual(@as(usize, 1), s.text(0, 0, 1, "abc", .text, 2));
    try t.expectEqual(@as(u21, 'c'), s.cells[0].ch);
    // A wide character that does not fit is left out, and nothing is written
    // outside the screen.
    try t.expectEqual(@as(usize, 0), s.text(9, 0, 1, "中", .text, 0));
    // Only the corner is on the screen; the cells before the box stay.
    var before: [8]Cell = undefined;
    @memcpy(&before, s.cells[0..8]);
    s.box(8, 0, 20, 5, "title", .dialog);
    try t.expectEqualSlices(Cell, &before, s.cells[0..8]);
    try t.expectEqual('╔', s.cells[8].ch);
    try t.expectEqual('═', s.cells[9].ch);
}

test "blocks go round what was drawn over an area" {
    const t = std.testing;
    var s: Screen = .{};
    defer s.deinit(t.allocator);
    try s.resize(t.allocator, 10, 6);
    s.fill(0, 0, 10, 6, ' ', .text);
    s.fill(1, 1, 8, 4, ' ', .page);
    var out: [8]Rect = undefined;
    const whole = s.blocks(.{ .x = 1, .y = 1, .cols = 8, .rows = 4 }, .page, &out);
    try t.expectEqualSlices(Rect, &.{.{ .x = 1, .y = 1, .cols = 8, .rows = 4 }}, whole);
    s.fill(3, 2, 2, 2, ' ', .dialog); // a box in the middle
    const round = s.blocks(.{ .x = 1, .y = 1, .cols = 8, .rows = 4 }, .page, &out);
    try t.expectEqualSlices(Rect, &.{
        .{ .x = 1, .y = 1, .cols = 8, .rows = 1 },
        .{ .x = 1, .y = 2, .cols = 2, .rows = 2 },
        .{ .x = 5, .y = 2, .cols = 4, .rows = 2 },
        .{ .x = 1, .y = 4, .cols = 8, .rows = 1 },
    }, round);
}

test "a half-covered wide character leaves the row its width" {
    const t = std.testing;
    var s: Screen = .{};
    try s.resize(t.allocator, 6, 1);
    defer s.deinit(t.allocator);
    for ([_]struct { usize, []const u8 }{ .{ 3, "ab\u{4e2d}|ef" }, .{ 2, "ab|\u{20}ef" } }) |case| {
        s.fill(0, 0, 6, 1, ' ', .dialog);
        _ = s.text(0, 0, 6, "ab\u{4e2d}ef", .dialog, 0);
        s.put(case[0], 0, '|', .dialog);
        var buf: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try s.write(&w, false);
        var plain: [32]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        const out = w.buffered();
        while (i < out.len) : (i += 1) {
            if (out[i] == 0x1b) {
                while (!std.ascii.isAlphabetic(out[i])) i += 1;
                continue;
            }
            plain[n] = out[i];
            n += 1;
        }
        const want = if (case[0] == 3) "ab |ef" else "ab| ef";
        try t.expectEqualStrings(want, plain[0..n]);
    }
}
