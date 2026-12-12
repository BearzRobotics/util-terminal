// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The words of a PDF page and where they lie, in the order they are read:
//! down one column, then down the next. Used to choose text to mark.
//!
//! A line of the page's text is cut where words stand far apart, so that two
//! columns never share a line; the pieces are then put in column order. This
//! is a guess from positions alone.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const isolate = @import("isolate.zig");
const input = @import("input.zig");
const notes = @import("notes.zig");
const book = @import("book.zig");
const book_pages = @import("book_pages.zig");

const Rect = notes.Rect;

pub const Word = struct {
    /// In fractions of the page as displayed.
    rect: Rect,
    text: []const u8,
    /// Which line it is of, counting in reading order.
    line: u32,
};

const max_words = 20_000;
const max_word = 200;

/// At most `max_word` bytes of a word, never cutting a character in two.
fn cutWord(text: []const u8) []const u8 {
    var n = @min(text.len, max_word);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

/// A piece of a line standing together.
const Piece = struct { rect: Rect, first: usize, end: usize };

fn join(a: Rect, b: Rect) Rect {
    return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
}

fn higher(_: void, a: Piece, b: Piece) bool {
    const ay = (a.rect.y0 + a.rect.y1) / 2;
    const by = (b.rect.y0 + b.rect.y1) / 2;
    if (@abs(ay - by) > (a.rect.y1 - a.rect.y0) / 2) return ay < by;
    return a.rect.x0 < b.rect.x0;
}

/// Append `pieces` to `out` in reading order. Where a gutter is found, what
/// lies left of it is read before what lies right, between the pieces that
/// cross it (headings and the like).
fn order(arena: Allocator, pieces: []Piece, out: *std.ArrayList(Piece), depth: u32) Allocator.Error!void {
    var gutter: ?f32 = null;
    var crossing: usize = std.math.maxInt(usize);
    var balance: usize = 0;
    if (pieces.len >= 6 and depth < 4) for (pieces[0..@min(pieces.len, 400)]) |candidate| {
        const x = candidate.rect.x1 + 0.004;
        var left: usize = 0;
        var right: usize = 0;
        for (pieces) |p| {
            if (p.rect.x1 <= x) left += 1 else if (p.rect.x0 >= x) right += 1;
        }
        const across = pieces.len - left - right;
        const smaller = @min(left, right);
        if (smaller < 3 or across * 4 > pieces.len) continue;
        if (across < crossing or (across == crossing and smaller > balance)) {
            gutter = x;
            crossing = across;
            balance = smaller;
        }
    };
    const x = gutter orelse {
        std.mem.sort(Piece, pieces, {}, higher);
        return out.appendSlice(arena, pieces);
    };
    std.mem.sort(Piece, pieces, {}, higher);
    var left: std.ArrayList(Piece) = .empty;
    var right: std.ArrayList(Piece) = .empty;
    for (pieces) |p| {
        if (p.rect.x1 <= x) {
            try left.append(arena, p);
        } else if (p.rect.x0 >= x) {
            try right.append(arena, p);
        } else {
            // Across the gutter: what stood above it is read first.
            try order(arena, left.items, out, depth + 1);
            try order(arena, right.items, out, depth + 1);
            left = .empty;
            right = .empty;
            try out.append(arena, p);
        }
    }
    try order(arena, left.items, out, depth + 1);
    try order(arena, right.items, out, depth + 1);
}

const Job = struct { bytes: []const u8, password: []const u8, page: usize };

/// Runs in the child. For each word: u32 line, the place, u16 length, text.
fn work(job: Job, arena: Allocator, w: *Io.Writer) u8 {
    find(job, arena, w) catch |e| return input.code(e);
    return 0;
}

fn writeWord(w: *Io.Writer, line: usize, rect: [4]f32, text: []const u8) Io.Writer.Error!void {
    try w.writeInt(u32, @intCast(line), .little);
    for (rect) |v| try w.writeInt(u32, @bitCast(v), .little);
    const kept = cutWord(text);
    try w.writeInt(u16, @intCast(kept.len), .little);
    try w.writeAll(kept);
}

fn find(job: Job, arena: Allocator, w: *Io.Writer) !void {
    if (book.looksLike(job.bytes)) {
        // A book's lines are in reading order already.
        var page = try book_pages.Page.open(arena, job.bytes, job.page);
        for (try page.lines(arena), 0..) |line, n| {
            for (line.words) |word| try writeWord(w, n, .{ word.x0, word.y0, word.x1, word.y1 }, word.text);
        }
        return;
    }
    var doc = try pdf.Document.open(arena, job.bytes, .{ .password = job.password });
    const list = try pdf.pages.PageList.build(&doc);
    const page = pdf.pages.page(&doc, list, job.page) orelse return;
    const size = page.displaySize();
    if (!(size.w > 0 and size.h > 0)) return;
    var rend = pdf.Renderer.init(&doc, .{ .graphics = false });
    var dl = try rend.render(arena, page);
    defer dl.deinit();
    const layout = try pdf.text.layout(arena, &dl);

    var words: std.ArrayList(Word) = .empty;
    var pieces: std.ArrayList(Piece) = .empty;
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    var line_start: usize = 0;
    var lines = std.mem.splitScalar(u8, layout.text, '\n');
    while (lines.next()) |line| : (line_start += line.len + 1) {
        var open = false;
        var it = std.mem.tokenizeAny(u8, line, " \t\r\x0c");
        while (it.next()) |text| {
            if (words.items.len == max_words) break;
            const at = line_start + (it.index - text.len);
            rects.clearRetainingCapacity();
            try layout.rectsFor(arena, @intCast(at), @intCast(at + text.len), &rects);
            if (rects.items.len == 0) continue;
            var box: Rect = undefined;
            for (rects.items, 0..) |r, i| {
                const one: Rect = .{ .x0 = @floatCast(r.x0 / size.w), .y0 = @floatCast(r.y0 / size.h), .x1 = @floatCast(r.x1 / size.w), .y1 = @floatCast(r.y1 / size.h) };
                box = if (i == 0) one else join(box, one);
            }
            // Off the page, or not a number.
            if (!(box.x0 < 1 and box.y0 < 1 and box.x1 > 0 and box.y1 > 0 and box.x0 <= box.x1 and box.y0 <= box.y1)) continue;
            box = .{ .x0 = @max(box.x0, 0), .y0 = @max(box.y0, 0), .x1 = @min(box.x1, 1), .y1 = @min(box.y1, 1) };
            if (open) {
                const piece = &pieces.items[pieces.items.len - 1];
                const last = words.items[words.items.len - 1].rect;
                // A wide gap, a step back or a change of height: a new piece.
                const height = box.y1 - box.y0;
                const in_widths = height * @as(f32, @floatCast(size.h / size.w));
                open = box.x0 - last.x1 <= in_widths * 1.1 and box.x0 >= last.x0 and @abs(box.y0 - last.y0) <= height;
                if (open) {
                    piece.rect = join(piece.rect, box);
                    piece.end += 1;
                }
            }
            if (!open) {
                try pieces.append(arena, .{ .rect = box, .first = words.items.len, .end = words.items.len + 1 });
                open = true;
            }
            try words.append(arena, .{ .rect = box, .text = cutWord(text), .line = 0 });
        }
    }

    var ordered: std.ArrayList(Piece) = .empty;
    try order(arena, pieces.items, &ordered, 0);
    for (ordered.items, 0..) |piece, n| {
        for (words.items[piece.first..piece.end]) |word| {
            try writeWord(w, n, .{ word.rect.x0, word.rect.y0, word.rect.x1, word.rect.y1 }, word.text);
        }
    }
}

/// The words of page `index`, from `arena`. None when the page has no text or
/// cannot be read.
pub fn pageWords(gpa: Allocator, arena: Allocator, bytes: []const u8, password: []const u8, index: usize) Allocator.Error![]const Word {
    const r = try isolate.run(gpa, Job{ .bytes = bytes, .password = password, .page = index }, work);
    defer gpa.free(r.output);
    if (r.status != .exited or r.status.exited != 0) return &.{};
    var out: std.ArrayList(Word) = .empty;
    var rest: []const u8 = r.output;
    while (rest.len >= 22 and out.items.len < max_words) {
        const line = std.mem.readInt(u32, rest[0..4], .little);
        var v: [4]f32 = undefined;
        for (&v, 0..) |*f, k| f.* = @bitCast(std.mem.readInt(u32, rest[4 + 4 * k ..][0..4], .little));
        const len = std.mem.readInt(u16, rest[20..22], .little);
        if (len > rest.len - 22) break;
        // The child is not trusted: places must be on the page.
        if (!(v[0] >= 0 and v[1] >= 0 and v[2] <= 1 and v[3] <= 1 and v[0] <= v[2] and v[1] <= v[3])) break;
        try out.append(arena, .{ .rect = .{ .x0 = v[0], .y0 = v[1], .x1 = v[2], .y1 = v[3] }, .text = try arena.dupe(u8, rest[22..][0..len]), .line = line });
        rest = rest[22 + len ..];
    }
    return out.items;
}

// ---- moving about ----

/// The first word of the line word `i` is in.
pub fn lineStart(words: []const Word, i: usize) usize {
    var n = i;
    while (n > 0 and words[n - 1].line == words[i].line) n -= 1;
    return n;
}

pub fn lineEnd(words: []const Word, i: usize) usize {
    var n = i;
    while (n + 1 < words.len and words[n + 1].line == words[i].line) n += 1;
    return n;
}

fn distanceSideways(r: Rect, x: f32) f32 {
    return @max(0, r.x0 - x, x - r.x1);
}

/// The word below (or above) word `i`: in the nearest line that way that
/// shares some width with its line, the word closest to `x`. At the foot of
/// a column, the next line in reading order. Null at either end of the page.
pub fn vertical(words: []const Word, i: usize, down: bool, x: f32) ?usize {
    if (i >= words.len) return null;
    const first = lineStart(words, i);
    const last = lineEnd(words, i);
    var span = words[first].rect;
    for (words[first .. last + 1]) |word| span = join(span, word.rect);
    const here = (words[i].rect.y0 + words[i].rect.y1) / 2;
    const height = words[i].rect.y1 - words[i].rect.y0;

    var best: ?usize = null;
    var gap: f32 = std.math.floatMax(f32);
    var aside: f32 = std.math.floatMax(f32);
    for (words, 0..) |word, n| {
        if (word.line == words[i].line) continue;
        const there = (word.rect.y0 + word.rect.y1) / 2;
        const away = if (down) there - here else here - there;
        if (away <= height / 2) continue;
        // The line as a whole must be above or below, not beside the gutter.
        var line_span = words[lineStart(words, n)].rect;
        line_span = join(line_span, words[lineEnd(words, n)].rect);
        if (line_span.x1 <= span.x0 or line_span.x0 >= span.x1) continue;
        const side = distanceSideways(word.rect, x);
        if (away < gap - height / 2 or (away < gap + height / 2 and side < aside)) {
            best = n;
            gap = @min(gap, away);
            aside = side;
        }
    }
    if (best) |n| return n;
    if (down) return if (last + 1 < words.len) last + 1 else null;
    return if (first > 0) first - 1 else null;
}

/// The word at or nearest a place on the page, if one is within `reach` of it
/// up or down.
pub fn nearest(words: []const Word, x: f32, y: f32, reach: f32) ?usize {
    var best: ?usize = null;
    var least: f32 = std.math.floatMax(f32);
    for (words, 0..) |word, i| {
        const dy = @max(0, word.rect.y0 - y, y - word.rect.y1);
        if (dy > reach) continue;
        const distance = dy * 4 + distanceSideways(word.rect, x);
        if (distance < least) {
            least = distance;
            best = i;
        }
    }
    return best;
}

test "two columns under a heading are read one after the other" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pieces: std.ArrayList(Piece) = .empty;
    // The heading, then rows of left and right, as a page's text gives them.
    try pieces.append(a, .{ .rect = .{ .x0 = 0.1, .y0 = 0.05, .x1 = 0.9, .y1 = 0.08 }, .first = 0, .end = 1 });
    for (0..4) |row| {
        const y = 0.1 + 0.05 * @as(f32, @floatFromInt(row));
        try pieces.append(a, .{ .rect = .{ .x0 = 0.1, .y0 = y, .x1 = 0.45, .y1 = y + 0.02 }, .first = 1 + row, .end = 2 + row });
        try pieces.append(a, .{ .rect = .{ .x0 = 0.55, .y0 = y, .x1 = 0.9, .y1 = y + 0.02 }, .first = 5 + row, .end = 6 + row });
    }
    var out: std.ArrayList(Piece) = .empty;
    try order(a, pieces.items, &out, 0);
    for (out.items, 0..) |p, n| try t.expectEqual(n, p.first);
}

test "down stays in its column, and goes on to the next at the foot" {
    const t = std.testing;
    const words = [_]Word{
        .{ .rect = .{ .x0 = 0.1, .y0 = 0.1, .x1 = 0.2, .y1 = 0.12 }, .text = "a", .line = 0 },
        .{ .rect = .{ .x0 = 0.1, .y0 = 0.2, .x1 = 0.2, .y1 = 0.22 }, .text = "b", .line = 1 },
        .{ .rect = .{ .x0 = 0.6, .y0 = 0.1, .x1 = 0.7, .y1 = 0.12 }, .text = "c", .line = 2 },
        .{ .rect = .{ .x0 = 0.6, .y0 = 0.2, .x1 = 0.7, .y1 = 0.22 }, .text = "d", .line = 3 },
    };
    try t.expectEqual(@as(?usize, 1), vertical(&words, 0, true, 0.15));
    try t.expectEqual(@as(?usize, 3), vertical(&words, 2, true, 0.65));
    try t.expectEqual(@as(?usize, 2), vertical(&words, 1, true, 0.15));
    try t.expectEqual(@as(?usize, 0), vertical(&words, 1, false, 0.15));
    try t.expectEqual(@as(?usize, null), vertical(&words, 3, true, 0.65));
    try t.expectEqual(@as(?usize, 2), nearest(&words, 0.62, 0.11, 0.05));
}
