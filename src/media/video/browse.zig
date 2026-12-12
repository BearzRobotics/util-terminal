// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The parts of the video browser that need no terminal: reading keys,
//! shortening names, sizing the preview, and filtering the list.

const std = @import("std");
const safe_text = @import("../../safe_text.zig");

pub const Key = union(enum) {
    up,
    down,
    left,
    right,
    page_up,
    page_down,
    home,
    end,
    enter,
    escape,
    backspace,
    quit,
    f2,
    f8,
    delete,
    /// Any other single byte (printable or not).
    byte: u8,
};

pub const Parsed = struct { key: Key, len: usize };

/// The first key in `bytes`, or null if `bytes` is empty. A lone ESC is the
/// Escape key; ESC followed by `[` or `O` is a cursor or editing key (unknown
/// ones are consumed and reported as Escape-less `byte` 0 so they do nothing).
pub fn nextKey(bytes: []const u8) ?Parsed {
    if (bytes.len == 0) return null;
    const b = bytes[0];
    if (b != 0x1b) return .{ .key = switch (b) {
        '\r', '\n' => .enter,
        0x7f, 0x08 => .backspace,
        else => .{ .byte = b },
    }, .len = 1 };
    if (bytes.len == 1 or (bytes[1] != '[' and bytes[1] != 'O')) return .{ .key = .escape, .len = 1 };
    // CSI / SS3: parameters, then a final byte 0x40-0x7E.
    var i: usize = 2;
    while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x3f) : (i += 1) {}
    if (i >= bytes.len) return .{ .key = .escape, .len = bytes.len };
    const params = bytes[2..i];
    const final = bytes[i];
    const len = i + 1;
    const key: Key = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        '~' => if (std.mem.eql(u8, params, "5")) .page_up else if (std.mem.eql(u8, params, "6")) .page_down else if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7")) .home else if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")) .end else if (std.mem.eql(u8, params, "3")) .delete else if (std.mem.eql(u8, params, "12")) .f2 else if (std.mem.eql(u8, params, "19")) .f8 else .{ .byte = 0 },
        'Q' => if (bytes[1] == 'O') .f2 else .{ .byte = 0 },
        else => .{ .byte = 0 },
    };
    return .{ .key = key, .len = len };
}

/// Copy `text` into `out` for the screen: control characters, C1 included, and
/// bytes that are not UTF-8 (a file name is untrusted) become `?` (see
/// `safe_text`), and if it is longer than `out`, the start is cut
/// off and replaced with `...` so the end, which tells files apart, stays.
/// Cuts only at a character boundary. Returns the part of `out` used.
pub fn fitName(out: []u8, text: []const u8) []const u8 {
    var start: usize = 0;
    var ellipsis = false;
    if (text.len > out.len) {
        ellipsis = out.len > 3;
        start = text.len - (out.len - if (ellipsis) @as(usize, 3) else 0);
        while (start < text.len and (text[start] & 0xc0) == 0x80) start += 1;
    }
    var n: usize = 0;
    if (ellipsis) {
        @memcpy(out[0..3], "...");
        n = 3;
    }
    // A replaced character is never longer than it was, so what fitted by
    // bytes still fits.
    return out[0 .. n + safe_text.copy(out[n..], text[start..], .mark).len];
}

/// As `fitName`, for a sentence: what is cut off is the end.
pub fn fitText(out: []u8, text: []const u8) []const u8 {
    if (text.len <= out.len) return fitName(out, text);
    var end = out.len -| 3;
    while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    const n = fitName(out[0..end], text[0..end]).len;
    const dots = @min(3, out.len - n);
    @memcpy(out[n..][0..dots], "..."[0..dots]);
    return out[0 .. n + dots];
}

pub const Cells = struct { cols: u32, rows: u32 };

/// Size of the preview in cells: as large as fits in `max_cols` x `max_rows`
/// at the picture's aspect ratio, and not more than twice its natural size.
pub fn previewCells(width: u32, height: u32, cell_w: u32, cell_h: u32, max_cols: u32, max_rows: u32) Cells {
    return previewCellsUpTo(width, height, cell_w, cell_h, max_cols, max_rows, 2);
}

/// As `previewCells`, but enlarged up to `max_scale` times the natural size
/// (a large view passes a big number: as large as the box allows).
pub fn previewCellsUpTo(width: u32, height: u32, cell_w: u32, cell_h: u32, max_cols: u32, max_rows: u32, max_scale: u32) Cells {
    if (width == 0 or height == 0 or max_cols == 0 or max_rows == 0) return .{ .cols = 1, .rows = 1 };
    const box_w: u64 = @as(u64, max_cols) * cell_w;
    const box_h: u64 = @as(u64, max_rows) * cell_h;
    var w: u64 = width;
    var h: u64 = height;
    // Scale to the box, at most 2x.
    if (box_w * h <= box_h * w) {
        h = @max(1, h * box_w / w);
        w = box_w;
    } else {
        w = @max(1, w * box_h / h);
        h = box_h;
    }
    w = @min(w, @as(u64, width) * max_scale);
    h = @min(h, @as(u64, height) * max_scale);
    const cols: u32 = @intCast(std.math.clamp((w + cell_w - 1) / cell_w, 1, max_cols));
    const rows: u32 = @intCast(std.math.clamp((h + cell_h - 1) / cell_h, 1, max_rows));
    return .{ .cols = cols, .rows = rows };
}

/// True when `name` contains every word of `query` (split on spaces),
/// ignoring case. An empty query matches everything.
pub fn matches(name: []const u8, query: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |w| {
        if (std.ascii.findIgnoreCase(name, w) == null) return false;
    }
    return true;
}

/// Move a selection by `delta` inside `[0, count)`.
pub fn move(sel: usize, delta: isize, count: usize) usize {
    if (count == 0) return 0;
    const target = @as(isize, @intCast(sel)) + delta;
    return @intCast(std.math.clamp(target, 0, @as(isize, @intCast(count)) - 1));
}

/// First list row to show so that `sel` is visible in `height` rows, keeping
/// the previous `top` when it already is.
pub fn scrollTop(top: usize, sel: usize, height: usize, count: usize) usize {
    if (height == 0 or count <= height) return 0;
    var t = top;
    if (sel < t) t = sel;
    if (sel >= t + height) t = sel + 1 - height;
    return @min(t, count - height);
}

test "nextKey: letters, enter, arrows, paging, lone escape" {
    const t = std.testing;
    try t.expectEqual(Key{ .byte = 'j' }, nextKey("j").?.key);
    try t.expectEqual(Key.enter, nextKey("\r").?.key);
    try t.expectEqual(Key.backspace, nextKey("\x7f").?.key);
    try t.expectEqual(Key.up, nextKey("\x1b[A").?.key);
    try t.expectEqual(@as(usize, 3), nextKey("\x1b[Aj").?.len);
    try t.expectEqual(Key.down, nextKey("\x1bOB").?.key);
    try t.expectEqual(Key.right, nextKey("\x1b[C").?.key);
    try t.expectEqual(Key.left, nextKey("\x1b[D").?.key);
    try t.expectEqual(Key.page_down, nextKey("\x1b[6~").?.key);
    try t.expectEqual(Key.page_up, nextKey("\x1b[5~").?.key);
    try t.expectEqual(Key.home, nextKey("\x1b[1~").?.key);
    try t.expectEqual(Key.end, nextKey("\x1b[F").?.key);
    try t.expectEqual(Key.escape, nextKey("\x1b").?.key);
    try t.expectEqual(Key.f2, nextKey("\x1bOQ").?.key);
    try t.expectEqual(Key.f2, nextKey("\x1b[12~").?.key);
    try t.expectEqual(Key.f8, nextKey("\x1b[19~").?.key);
    try t.expectEqual(Key.delete, nextKey("\x1b[3~").?.key);
    try t.expectEqual(Key.escape, nextKey("\x1bx").?.key);
    try t.expect(nextKey("") == null);
    // An unknown sequence is consumed whole and does nothing.
    const p = nextKey("\x1b[1;5Zq").?;
    try t.expectEqual(Key{ .byte = 0 }, p.key);
    try t.expectEqual(@as(usize, 6), p.len);
    // An unfinished sequence is dropped, not read as keys.
    try t.expectEqual(@as(usize, 4), nextKey("\x1b[1;").?.len);
}

test "fitName: short names kept, long ones cut at the start, controls hidden" {
    const t = std.testing;
    var buf: [10]u8 = undefined;
    try t.expectEqualStrings("a/b.mp4", fitName(&buf, "a/b.mp4"));
    try t.expectEqualStrings("...vie.mp4", fitName(&buf, "dir/sub/movie.mp4"));
    try t.expectEqualStrings("...e.mp4", fitName(buf[0..8], "dir/sub/movie.mp4"));
    try t.expectEqualStrings("a?b", fitName(&buf, "a\x1bb"));
    // A cut never starts inside a multi-byte character.
    var small: [6]u8 = undefined;
    const r = fitName(&small, "ab\u{e9}\u{e9}\u{e9}");
    try t.expect(std.unicode.utf8ValidateSlice(r[3..]));
}

test "previewCells fits the box and keeps the aspect" {
    const t = std.testing;
    const a = previewCells(600, 200, 10, 20, 40, 20);
    try t.expectEqual(@as(u32, 40), a.cols); // wide strip: limited by width
    try t.expectEqual(@as(u32, 7), a.rows); // 400 x 133 px -> 7 rows of 20
    const b = previewCells(100, 400, 10, 20, 40, 10);
    try t.expectEqual(@as(u32, 5), b.cols); // tall: limited by height, 50 x 200
    try t.expectEqual(@as(u32, 10), b.rows);
    // Never more than twice the natural size.
    const c = previewCells(20, 20, 10, 20, 100, 100);
    try t.expect(c.cols <= 4 and c.rows <= 2);
    try t.expectEqual(@as(u32, 1), previewCells(0, 5, 10, 20, 10, 10).cols);
    // A large view fills the box.
    const d = previewCellsUpTo(20, 20, 10, 20, 100, 10, 1000);
    try t.expectEqual(@as(u32, 10), d.rows);
}

test "matches: all words, any case" {
    const t = std.testing;
    try t.expect(matches("Holiday/Beach-2024.MP4", "beach 2024"));
    try t.expect(!matches("Holiday/Beach-2024.MP4", "beach 2023"));
    try t.expect(matches("x", ""));
}

test "move and scrollTop" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 0), move(0, -1, 5));
    try t.expectEqual(@as(usize, 4), move(3, 10, 5));
    try t.expectEqual(@as(usize, 0), move(0, 3, 0));
    try t.expectEqual(@as(usize, 0), scrollTop(0, 2, 10, 5));
    try t.expectEqual(@as(usize, 5), scrollTop(0, 14, 10, 30));
    try t.expectEqual(@as(usize, 5), scrollTop(5, 8, 10, 30));
    try t.expectEqual(@as(usize, 2), scrollTop(5, 2, 10, 30));
    try t.expectEqual(@as(usize, 20), scrollTop(25, 29, 10, 30));
}

test "a sentence loses its end" {
    var buf: [10]u8 = undefined;
    try std.testing.expectEqualStrings("cannot ...", fitText(&buf, "cannot be decoded"));
    try std.testing.expectEqualStrings("short", fitText(&buf, "short"));
}

test "fitName: hostile names are cleaned like everywhere else, cut or not" {
    try safe_text.expectHostileCleaned(struct {
        fn f(in: []const u8, out: []u8) []const u8 {
            return fitName(out, in);
        }
    }.f);
    // A C1 character in the part that is kept, after the cut.
    var buf: [10]u8 = undefined;
    try std.testing.expectEqualStrings("...9?2Jab", fitName(&buf, "0123456789\u{9b}2Jab"));
}
