// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Where the text searched for lies on a page, and painting it onto a picture
//! of that page. The places are found in a child process (decision 0009).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const isolate = @import("isolate.zig");
const input = @import("input.zig");
const book = @import("book.zig");
const book_pages = @import("book_pages.zig");

/// Most places marked on one page.
pub const max_spans = 4096;

/// One match.
pub const Span = struct {
    /// Line of the page's text in reading order, from 0.
    line: u32,
    /// Fractions of the page as displayed, from its top left corner.
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

const span_bytes = 20;

const Job = struct { bytes: []const u8, password: []const u8, page: usize, needle: []const u8 };

/// Runs in the child. Writes each span as a u32 and four f32.
fn work(job: Job, arena: Allocator, w: *Io.Writer) u8 {
    find(job, arena, w) catch |e| return input.code(e);
    return 0;
}

/// Matches in a book: within a line, as in a PDF.
fn findInBook(job: Job, arena: Allocator, w: *Io.Writer) !void {
    var page = try book_pages.Page.open(arena, job.bytes, job.page);
    var written: usize = 0;
    for (try page.lines(arena), 0..) |line, n| {
        var from: usize = 0;
        while (std.ascii.findIgnoreCase(line.text[from..], job.needle)) |found| {
            const start = from + found;
            const end = start + @max(job.needle.len, 1);
            // The words the match touches.
            var at: usize = 0;
            var box: ?[4]f32 = null;
            for (line.words) |word| {
                if (at < end and at + word.text.len > start) {
                    const b = box orelse [4]f32{ word.x0, word.y0, word.x1, word.y1 };
                    box = .{ @min(b[0], word.x0), @min(b[1], word.y0), @max(b[2], word.x1), @max(b[3], word.y1) };
                }
                at += word.text.len + 1;
            }
            if (box) |b| {
                if (written == max_spans) return;
                written += 1;
                try w.writeInt(u32, @intCast(n), .little);
                for (b) |v| try w.writeInt(u32, @bitCast(v), .little);
            }
            from = @min(end, line.text.len);
        }
    }
}

fn find(job: Job, arena: Allocator, w: *Io.Writer) !void {
    if (job.needle.len == 0) return;
    if (book.looksLike(job.bytes)) return findInBook(job, arena, w);
    var doc = try pdf.Document.open(arena, job.bytes, .{ .password = job.password });
    const list = try pdf.pages.PageList.build(&doc);
    const page = pdf.pages.page(&doc, list, job.page) orelse return;
    const size = page.displaySize();
    if (!(size.w > 0 and size.h > 0)) return;
    var rend = pdf.Renderer.init(&doc, .{ .graphics = false });
    var dl = try rend.render(arena, page);
    defer dl.deinit();
    const layout = try pdf.text.layout(arena, &dl);
    var found: std.ArrayList([2]u32) = .empty;
    try layout.find(arena, job.needle, &found);
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    var line: u32 = 0;
    var counted: usize = 0;
    var written: usize = 0;
    for (found.items) |m| {
        line += @intCast(std.mem.count(u8, layout.text[counted..m[0]], "\n"));
        counted = m[0];
        rects.clearRetainingCapacity();
        try layout.rectsFor(arena, m[0], m[1], &rects);
        if (rects.items.len == 0) continue;
        // A match lies on one line of text, so one box holds it; turned text
        // would otherwise get a box for every letter.
        var r = rects.items[0];
        for (rects.items[1..]) |o| r = .{ .x0 = @min(r.x0, o.x0), .y0 = @min(r.y0, o.y0), .x1 = @max(r.x1, o.x1), .y1 = @max(r.y1, o.y1) };
        if (written == max_spans) return;
        written += 1;
        try w.writeInt(u32, line, .little);
        for ([_]f64{ r.x0 / size.w, r.y0 / size.h, r.x1 / size.w, r.y1 / size.h }) |v| {
            try w.writeInt(u32, @bitCast(@as(f32, @floatCast(v))), .little);
        }
    }
}

/// Read what `work` wrote, dropping places that are not on the page.
fn decode(gpa: Allocator, data: []const u8) Allocator.Error![]Span {
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(gpa);
    var i: usize = 0;
    while (i + span_bytes <= data.len and spans.items.len < max_spans) : (i += span_bytes) {
        var v: [4]f32 = undefined;
        for (&v, 0..) |*f, k| f.* = @bitCast(std.mem.readInt(u32, data[i + 4 + 4 * k ..][0..4], .little));
        // Also false for a NaN.
        if (!(v[0] < 1 and v[1] < 1 and v[2] > 0 and v[3] > 0 and v[0] <= v[2] and v[1] <= v[3])) continue;
        try spans.append(gpa, .{
            .line = std.mem.readInt(u32, data[i..][0..4], .little),
            .x0 = @max(v[0], 0),
            .y0 = @max(v[1], 0),
            .x1 = @min(v[2], 1),
            .y1 = @min(v[3], 1),
        });
    }
    return spans.toOwnedSlice(gpa);
}

/// The places on page `index` (from 0) of `needle`, ignoring the case of
/// ASCII letters. None when the page cannot be read. The caller frees them.
pub fn locate(gpa: Allocator, bytes: []const u8, password: []const u8, index: usize, needle: []const u8) Allocator.Error![]Span {
    const r = try isolate.run(gpa, Job{ .bytes = bytes, .password = password, .page = index, .needle = needle }, work);
    defer gpa.free(r.output);
    if (r.status != .exited or r.status.exited != 0) return &.{};
    return decode(gpa, r.output);
}

/// A rectangle of whole pixels.
pub const Pixels = struct { x0: usize, y0: usize, x1: usize, y1: usize };

/// The pixels of `s` on a picture of the page, a little wider than the glyphs.
pub fn pixels(s: Span, width: u32, height: u32) Pixels {
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    return .{
        .x0 = @as(usize, @intFromFloat(s.x0 * w)) -| 1,
        .y0 = @as(usize, @intFromFloat(s.y0 * h)) -| 1,
        .x1 = @min(width, @as(usize, @intFromFloat(@ceil(s.x1 * w))) + 1),
        .y1 = @min(height, @as(usize, @intFromFloat(@ceil(s.y1 * h))) + 1),
    };
}

const Look = struct {
    /// Multiplied into the page, so dark text stays dark on a light page.
    tint: [3]u8,
    /// Drawn solid, so that the place shows on a dark page too.
    edge: [3]u8,
};

const other: Look = .{ .tint = .{ 255, 235, 60 }, .edge = .{ 225, 165, 0 } };
const current: Look = .{ .tint = .{ 255, 160, 40 }, .edge = .{ 220, 60, 0 } };

/// Mark the spans on `rgba`: those of `line` strongly, with a frame, the
/// others lightly, with an underline.
pub fn paint(rgba: []u8, width: u32, height: u32, spans: []const Span, line: ?usize) void {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    for (spans) |s| {
        const here = line != null and line.? == s.line;
        const look = if (here) current else other;
        const r = pixels(s, width, height);
        var y = r.y0;
        while (y < r.y1) : (y += 1) {
            var x = r.x0;
            while (x < r.x1) : (x += 1) {
                const px = rgba[(y * width + x) * 4 ..][0..3];
                const edge = y + 2 >= r.y1 or (here and (y < r.y0 + 2 or x < r.x0 + 2 or x + 2 >= r.x1));
                for (px, look.tint, look.edge) |*c, t, e| {
                    c.* = if (edge) e else @intCast(@as(u16, c.*) * t / 255);
                }
            }
        }
    }
}

test "spans off the page, backwards or not numbers are dropped" {
    const t = std.testing;
    var data: [3 * span_bytes + 3]u8 = undefined;
    const put = struct {
        fn put(out: []u8, line: u32, v: [4]f32) void {
            std.mem.writeInt(u32, out[0..4], line, .little);
            for (v, 0..) |f, k| std.mem.writeInt(u32, out[4 + 4 * k ..][0..4], @bitCast(f), .little);
        }
    }.put;
    put(data[0..], 7, .{ -0.1, 0.2, 0.5, 1.5 });
    put(data[span_bytes..], 1, .{ std.math.nan(f32), 0, 1, 1 });
    put(data[2 * span_bytes ..], 2, .{ 0.6, 0, 0.5, 1 });
    const spans = try decode(t.allocator, &data);
    defer t.allocator.free(spans);
    try t.expectEqual(@as(usize, 1), spans.len);
    try t.expectEqual(@as(u32, 7), spans[0].line);
    try t.expectEqual(@as(f32, 0), spans[0].x0);
    try t.expectEqual(@as(f32, 1), spans[0].y1);
}

test "painting stays inside the picture and marks the current line differently" {
    const t = std.testing;
    var rgba: [10 * 10 * 4]u8 = @splat(255);
    paint(&rgba, 10, 10, &.{
        .{ .line = 0, .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 0.4 },
        .{ .line = 1, .x0 = 0, .y0 = 0.6, .x1 = 1, .y1 = 1 },
    }, 1);
    const at = struct {
        fn at(p: []const u8, x: usize, y: usize) [4]u8 {
            return p[(y * 10 + x) * 4 ..][0..4].*;
        }
    }.at;
    try t.expectEqual([4]u8{ 255, 235, 60, 255 }, at(&rgba, 5, 1)); // tint
    try t.expectEqual([4]u8{ 225, 165, 0, 255 }, at(&rgba, 5, 4)); // underline
    try t.expectEqual([4]u8{ 220, 60, 0, 255 }, at(&rgba, 0, 9)); // frame
    try t.expectEqual([4]u8{ 255, 160, 40, 255 }, at(&rgba, 5, 7));
}
