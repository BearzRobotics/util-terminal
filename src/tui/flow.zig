// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Scrolling through pages of differing heights, either one page at a time or
//! with each page following the last after a gap. Row counts are asked for
//! only for the pages concerned.
//!
//! `pages` is anything with `count() usize` and `rows(page) usize` (at least 1).

const std = @import("std");

/// Rows left empty between two pages.
pub const gap = 1;

/// The first row on screen: row `top` of `page`.
pub const Position = struct { page: usize = 0, top: usize = 0 };

/// A stretch of one page on screen: `rows` rows of `page`, from its row
/// `first`, starting `y` rows down the view.
pub const Part = struct { page: usize, y: usize, first: usize, rows: usize };

/// What is on screen. At most `out.len` pages are listed.
pub fn layout(pages: anytype, at: Position, view: usize, continuous: bool, out: []Part) []Part {
    var n: usize = 0;
    var y: usize = 0;
    var page = at.page;
    var first = at.top;
    while (y < view and n < out.len and page < pages.count()) {
        const rows = pages.rows(page);
        const show = @min(rows -| first, view - y);
        if (show > 0) {
            out[n] = .{ .page = page, .y = y, .first = first, .rows = show };
            n += 1;
        }
        if (!continuous) break;
        y += show + gap;
        page += 1;
        first = 0;
    }
    return out[0..n];
}

fn up(pages: anytype, at: *Position, by: usize) void {
    var left = by;
    while (left > 0) {
        if (left <= at.top) {
            at.top -= left;
            return;
        }
        if (at.page == 0) {
            at.top = 0;
            return;
        }
        left -= at.top + 1;
        at.page -= 1;
        at.top = pages.rows(at.page) - 1;
    }
}

/// Whether the pages from `at` on fill fewer than `view` rows.
fn short(pages: anytype, at: Position, view: usize) bool {
    var have = pages.rows(at.page) -| at.top;
    var page = at.page + 1;
    while (have < view and page < pages.count()) : (page += 1) have += gap + pages.rows(page);
    return have < view;
}

/// In continuous scrolling, do not leave the screen empty below the last page.
pub fn settle(pages: anytype, at: *Position, view: usize) void {
    while ((at.top > 0 or at.page > 0) and short(pages, at.*, view)) up(pages, at, 1);
}

/// Move `by` rows (negative is towards the start). One page at a time, a
/// move past the end of a page goes to the next one.
pub fn scroll(pages: anytype, at: *Position, by: isize, view: usize, continuous: bool) void {
    if (pages.count() == 0) return;
    if (!continuous) {
        const last = pages.rows(at.page) -| view;
        if (by > 0) {
            if (at.top < last) {
                at.top = @min(last, at.top + @as(usize, @intCast(by)));
            } else if (at.page + 1 < pages.count()) {
                at.* = .{ .page = at.page + 1, .top = 0 };
            }
        } else if (at.top > 0) {
            at.top -|= @intCast(-by);
        } else if (at.page > 0) {
            at.page -= 1;
            at.top = pages.rows(at.page) -| view;
        }
        return;
    }
    if (by < 0) return up(pages, at, @intCast(-by));
    var left: usize = @intCast(by);
    while (left > 0) {
        const below = pages.rows(at.page) - 1 -| at.top;
        if (left <= below) {
            at.top += left;
            break;
        }
        if (at.page + 1 >= pages.count()) {
            at.top += below;
            break;
        }
        left -= below + 1;
        at.page += 1;
        at.top = 0;
    }
    settle(pages, at, view);
}

const Fake = struct {
    heights: []const usize,
    fn count(f: Fake) usize {
        return f.heights.len;
    }
    fn rows(f: Fake, page: usize) usize {
        return f.heights[page];
    }
};

test "continuous: pages follow each other, and the end stays full" {
    const t = std.testing;
    const pages: Fake = .{ .heights = &.{ 10, 10, 10 } };
    var at: Position = .{};
    scroll(pages, &at, 3, 8, true);
    try t.expectEqual(Position{ .page = 0, .top = 3 }, at);
    var out: [4]Part = undefined;
    const parts = layout(pages, at, 8, true, &out);
    try t.expectEqual(@as(usize, 1), parts.len);
    scroll(pages, &at, 3, 8, true);
    const two = layout(pages, at, 8, true, &out);
    try t.expectEqual(@as(usize, 2), two.len);
    try t.expectEqual(Part{ .page = 1, .y = 5, .first = 0, .rows = 3 }, two[1]);
    scroll(pages, &at, 1000, 8, true);
    try t.expectEqual(Position{ .page = 2, .top = 2 }, at);
    scroll(pages, &at, -3, 8, true);
    try t.expectEqual(Position{ .page = 1, .top = 9 }, at);
    scroll(pages, &at, -1000, 8, true);
    try t.expectEqual(Position{}, at);
}

test "continuous: pages shorter than the screen" {
    const t = std.testing;
    const pages: Fake = .{ .heights = &.{ 3, 3 } };
    var at: Position = .{};
    scroll(pages, &at, 5, 20, true);
    try t.expectEqual(Position{}, at);
    var out: [4]Part = undefined;
    try t.expectEqual(@as(usize, 2), layout(pages, at, 20, true, &out).len);
}

test "one page at a time" {
    const t = std.testing;
    const pages: Fake = .{ .heights = &.{ 10, 4 } };
    var at: Position = .{};
    scroll(pages, &at, 7, 8, false);
    try t.expectEqual(Position{ .page = 0, .top = 2 }, at);
    scroll(pages, &at, 1, 8, false);
    try t.expectEqual(Position{ .page = 1, .top = 0 }, at);
    scroll(pages, &at, -1, 8, false);
    try t.expectEqual(Position{ .page = 0, .top = 2 }, at);
    var out: [4]Part = undefined;
    try t.expectEqual(@as(usize, 1), layout(pages, at, 8, false, &out).len);
}
