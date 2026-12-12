// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Highlights and notes on a PDF. They are kept in a text file beside the
//! document and the document is left alone; on request they are written into
//! it as PDF annotations. Everything that reads the PDF runs in a child
//! process (decision 0009).
//!
//! The file has a header line and one mark a line, in four fields separated
//! by tabs: the page, from 1; the places, as `x0,y0,x1,y1` joined by `;`, in
//! fractions of the page as displayed, from its top left corner (empty for a
//! note on the page as a whole); the text marked; and the note. In the last
//! two, `\\`, `\t` and `\n` stand for a backslash, a tab and a new line.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const isolate = @import("isolate.zig");
const input = @import("input.zig");
const book = @import("book.zig");
const book_pages = @import("book_pages.zig");

pub const header = "# pview notes 1";
pub const file_suffix = ".notes";

/// Limits of one document's marks; also what is read from a file.
pub const max_marks = 10_000;
pub const max_rects = 256;
pub const max_text = 4096;
pub const max_file = 8 << 20;

pub const Rect = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

pub const Mark = struct {
    /// Page index, from 0.
    page: u32,
    rects: []const Rect,
    quote: []const u8 = "",
    note: []const u8 = "",
};

// ---- the file ----

fn escape(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| switch (c) {
        '\\' => try w.writeAll("\\\\"),
        '\t' => try w.writeAll("\\t"),
        '\n' => try w.writeAll("\\n"),
        '\r' => {},
        else => try w.writeByte(c),
    };
}

/// Control characters become spaces, so that a note cannot work the terminal
/// it is shown on; new lines are kept. Too long a text is cut and a byte that
/// is not UTF-8 ends it; `whole` says whether neither happened.
fn decode(arena: Allocator, field: []const u8, whole: *bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < field.len) : (i += 1) {
        if (out.items.len >= max_text) {
            whole.* = false;
            break;
        }
        var c = field[i];
        if (c == '\\' and i + 1 < field.len) {
            i += 1;
            c = switch (field[i]) {
                't' => ' ',
                'n' => '\n',
                else => field[i],
            };
        } else if (c < 0x20 or c == 0x7f) c = ' ';
        try out.append(arena, c);
    }
    while (out.items.len > 0 and !std.unicode.utf8ValidateSlice(out.items)) {
        _ = out.pop();
        whole.* = false;
    }
    return out.items;
}

fn unescape(arena: Allocator, field: []const u8) Allocator.Error![]const u8 {
    var whole = true;
    return decode(arena, field, &whole);
}

pub fn write(w: *Io.Writer, marks: []const Mark) Io.Writer.Error!void {
    try w.writeAll(header ++ "\n");
    for (marks) |m| {
        try w.print("{d}\t", .{m.page + 1});
        for (m.rects, 0..) |r, i| {
            if (i > 0) try w.writeByte(';');
            try w.print("{d:.5},{d:.5},{d:.5},{d:.5}", .{ r.x0, r.y0, r.x1, r.y1 });
        }
        try w.writeByte('\t');
        try escape(w, m.quote);
        try w.writeByte('\t');
        try escape(w, m.note);
        try w.writeByte('\n');
    }
}

pub const ParseError = error{ OutOfMemory, NotNotes };

/// The marks of a notes file, from `arena`. Lines that make no sense are left
/// out and counted in `skipped`, so that the caller does not write over them
/// unawares.
pub fn parse(arena: Allocator, data: []const u8, skipped: *usize) ParseError![]Mark {
    skipped.* = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    const first = lines.next() orelse return error.NotNotes;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, first, "\r"), header)) return error.NotNotes;
    var marks: std.ArrayList(Mark) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (marks.items.len == max_marks) {
            skipped.* += 1;
            continue;
        }
        if (try parseLine(arena, line)) |m| try marks.append(arena, m) else skipped.* += 1;
    }
    return marks.items;
}

fn parseLine(arena: Allocator, line: []const u8) Allocator.Error!?Mark {
    var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), '\t');
    const page = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    if (page == 0) return null;
    const places = fields.next() orelse return null;
    var rects: std.ArrayList(Rect) = .empty;
    var it = std.mem.splitScalar(u8, places, ';');
    while (it.next()) |place| {
        if (place.len == 0) continue;
        var values = std.mem.splitScalar(u8, place, ',');
        var v: [4]f32 = undefined;
        for (&v) |*f| f.* = std.fmt.parseFloat(f32, values.next() orelse return null) catch return null;
        if (values.next() != null or !onPage(v) or rects.items.len == max_rects) return null;
        try rects.append(arena, .{ .x0 = v[0], .y0 = v[1], .x1 = v[2], .y1 = v[3] });
    }
    // What cannot be kept whole makes the line "not understood", so that the
    // file is not written over it.
    var whole = true;
    const quote = try decode(arena, fields.next() orelse "", &whole);
    const note = try decode(arena, fields.next() orelse "", &whole);
    if (!whole or fields.next() != null) return null;
    return .{ .page = page - 1, .rects = rects.items, .quote = quote, .note = note };
}

/// False for a NaN too.
fn onPage(v: [4]f32) bool {
    return v[0] >= 0 and v[1] >= 0 and v[2] <= 1 and v[3] <= 1 and v[0] <= v[2] and v[1] <= v[3];
}

// ---- what the document itself says ----

const rect_bytes = 16;

fn writeRect(w: *Io.Writer, r: [4]f64) Io.Writer.Error!void {
    for (r) |v| try w.writeInt(u32, @bitCast(@as(f32, @floatCast(v))), .little);
}

/// A rectangle clamped to the page; null if nothing of it is there.
fn readRect(data: []const u8) ?Rect {
    var v: [4]f32 = undefined;
    for (&v, 0..) |*f, k| f.* = @bitCast(std.mem.readInt(u32, data[4 * k ..][0..4], .little));
    if (!(v[0] < 1 and v[1] < 1 and v[2] > 0 and v[3] > 0 and v[0] <= v[2] and v[1] <= v[3])) return null;
    return .{ .x0 = @max(v[0], 0), .y0 = @max(v[1], 0), .x1 = @min(v[2], 1), .y1 = @min(v[3], 1) };
}

pub const Line = struct {
    /// Null for a line with nothing to point at.
    rect: ?Rect,
    text: []const u8,
};

const Job = struct { bytes: []const u8, password: []const u8, page: usize };

/// Runs in the child. For each line of the page's text: u8 whether it has a
/// place, the place, u32 length and the text.
fn linesWork(job: Job, arena: Allocator, w: *Io.Writer) u8 {
    findLines(job, arena, w) catch |e| return input.code(e);
    return 0;
}

fn findLines(job: Job, arena: Allocator, w: *Io.Writer) !void {
    if (book.looksLike(job.bytes)) {
        var page = try book_pages.Page.open(arena, job.bytes, job.page);
        for (try page.lines(arena)) |line| {
            var box: [4]f64 = .{ line.words[0].x0, line.words[0].y0, line.words[0].x1, line.words[0].y1 };
            for (line.words) |r| box = .{ @min(box[0], r.x0), @min(box[1], r.y0), @max(box[2], r.x1), @max(box[3], r.y1) };
            try w.writeByte(1);
            try writeRect(w, box);
            const kept = line.text[0..@min(line.text.len, max_text)];
            try w.writeInt(u32, @intCast(kept.len), .little);
            try w.writeAll(kept);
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
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    var start: usize = 0;
    var lines = std.mem.splitScalar(u8, layout.text, '\n');
    while (lines.next()) |line| : (start += line.len + 1) {
        rects.clearRetainingCapacity();
        if (line.len > 0) try layout.rectsFor(arena, @intCast(start), @intCast(start + line.len), &rects);
        var box: [4]f64 = @splat(0);
        for (rects.items, 0..) |r, i| {
            box = if (i == 0) .{ r.x0, r.y0, r.x1, r.y1 } else .{ @min(box[0], r.x0), @min(box[1], r.y0), @max(box[2], r.x1), @max(box[3], r.y1) };
        }
        try w.writeByte(@intFromBool(rects.items.len > 0));
        try writeRect(w, .{ box[0] / size.w, box[1] / size.h, box[2] / size.w, box[3] / size.h });
        const kept = line[0..@min(line.len, max_text)];
        try w.writeInt(u32, @intCast(kept.len), .little);
        try w.writeAll(kept);
    }
}

/// The lines of page `index` and where they lie, from `arena`. None when the
/// page cannot be read.
pub fn pageLines(gpa: Allocator, arena: Allocator, bytes: []const u8, password: []const u8, index: usize) Allocator.Error![]Line {
    const r = try isolate.run(gpa, Job{ .bytes = bytes, .password = password, .page = index }, linesWork);
    defer gpa.free(r.output);
    if (r.status != .exited or r.status.exited != 0) return &.{};
    var out: std.ArrayList(Line) = .empty;
    var data: []const u8 = r.output;
    while (data.len >= 1 + rect_bytes + 4 and out.items.len < 100_000) {
        const placed = data[0] != 0;
        const rect = readRect(data[1..]);
        const len = std.mem.readInt(u32, data[1 + rect_bytes ..][0..4], .little);
        data = data[1 + rect_bytes + 4 ..];
        if (len > data.len) break;
        var text: []const u8 = try arena.dupe(u8, data[0..len]);
        while (text.len > 0 and !std.unicode.utf8ValidateSlice(text)) text = text[0 .. text.len - 1];
        try out.append(arena, .{ .rect = if (placed) rect else null, .text = text });
        data = data[len..];
    }
    return out.items;
}

/// Runs in the child. For each highlight, underline, strike-out or note on
/// the pages asked for: u32 page, u32 count of places, the places, u32 length
/// and the comment.
const Range = struct { bytes: []const u8, password: []const u8, first: usize, count: usize };

fn annotationWork(job: Range, arena: Allocator, w: *Io.Writer) u8 {
    findAnnotations(job, arena, w) catch |e| return input.code(e);
    return 0;
}

fn findAnnotations(job: Range, arena: Allocator, w: *Io.Writer) !void {
    var doc = try pdf.Document.open(arena, job.bytes, .{ .password = job.password });
    const list = try pdf.pages.PageList.build(&doc);
    const end = @min(job.first +| job.count, list.entries.len);
    var written: usize = 0;
    var index = job.first;
    while (index < end) : (index += 1) {
        const page = pdf.pages.page(&doc, list, index) orelse continue;
        const size = page.displaySize();
        if (!(size.w > 0 and size.h > 0)) continue;
        const to_display = pdf.interp.baseMatrix(page);
        for (try pdf.annot.list(arena, &doc, page)) |a| {
            switch (a.kind) {
                .highlight, .underline, .strikeout, .squiggly, .note => {},
                else => continue,
            }
            // Hidden, or not to be shown on screen (12.5.3).
            if (a.flags & (2 | 32) != 0) continue;
            if (written == max_marks) return;
            written += 1;
            const quads = @min(a.quads.len / 8, max_rects);
            const places: usize = if (a.kind == .note or quads == 0) 1 else quads;
            try w.writeInt(u32, @intCast(index), .little);
            try w.writeInt(u32, @intCast(places), .little);
            for (0..places) |i| {
                var corners: [8]f64 = undefined;
                if (a.kind == .note or quads == 0) {
                    corners = .{ a.rect.x0, a.rect.y0, a.rect.x1, a.rect.y1, a.rect.x0, a.rect.y0, a.rect.x1, a.rect.y1 };
                } else corners = a.quads[i * 8 ..][0..8].*;
                var box: [4]f64 = .{ std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
                for (0..4) |k| {
                    const p = to_display.apply(corners[2 * k], corners[2 * k + 1]);
                    box = .{ @min(box[0], p.x), @min(box[1], p.y), @max(box[2], p.x), @max(box[3], p.y) };
                }
                try writeRect(w, .{ box[0] / size.w, box[1] / size.h, box[2] / size.w, box[3] / size.h });
            }
            const comment = a.contents[0..@min(a.contents.len, max_text)];
            try w.writeInt(u32, @intCast(comment.len), .little);
            try w.writeAll(comment);
        }
    }
}

/// The highlights and notes already in the document, on `count` pages from
/// `first`, from `arena`.
pub fn inDocument(gpa: Allocator, arena: Allocator, bytes: []const u8, password: []const u8, first: usize, count: usize) Allocator.Error![]Mark {
    const r = try isolate.run(gpa, Range{ .bytes = bytes, .password = password, .first = first, .count = count }, annotationWork);
    defer gpa.free(r.output);
    if (r.status != .exited or r.status.exited != 0) return &.{};
    var out: std.ArrayList(Mark) = .empty;
    var data: []const u8 = r.output;
    while (data.len >= 8 and out.items.len < max_marks) {
        const page = std.mem.readInt(u32, data[0..4], .little);
        const places = std.mem.readInt(u32, data[4..8], .little);
        data = data[8..];
        if (places > max_rects or places * rect_bytes + 4 > data.len) break;
        var rects: std.ArrayList(Rect) = .empty;
        for (0..places) |i| if (readRect(data[i * rect_bytes ..])) |rect| try rects.append(arena, rect);
        data = data[places * rect_bytes ..];
        const len = std.mem.readInt(u32, data[0..4], .little);
        data = data[4..];
        if (len > data.len) break;
        // Through the same cleaning as a notes file.
        var raw: Io.Writer.Allocating = .init(arena);
        escape(&raw.writer, data[0..len]) catch return error.OutOfMemory;
        try out.append(arena, .{ .page = page, .rects = rects.items, .note = try unescape(arena, raw.written()) });
        data = data[len..];
    }
    return out.items;
}

// ---- writing into the document ----

const SaveJob = struct { bytes: []const u8, password: []const u8, marks: []const Mark };

const cannot_update: u8 = 30;

/// Runs in the child. Writes what is to be appended to the file.
fn saveWork(job: SaveJob, arena: Allocator, w: *Io.Writer) u8 {
    append(job, arena, w) catch |e| return switch (e) {
        error.Encrypted, error.Repaired => cannot_update,
        else => input.code(e),
    };
    return 0;
}

fn append(job: SaveJob, arena: Allocator, w: *Io.Writer) !void {
    var doc = try pdf.Document.open(arena, job.bytes, .{ .password = job.password });
    const list = try pdf.pages.PageList.build(&doc);
    var update = try pdf.write.Update.init(arena, &doc);
    defer update.deinit();
    for (job.marks) |m| {
        const page = pdf.pages.page(&doc, list, m.page) orelse return error.NoSuchPage;
        const size = page.displaySize();
        const meta: pdf.annot.Meta = .{ .contents = m.note };
        if (m.rects.len == 0) {
            _ = try pdf.annot.addNote(&update, page, 24, 24, meta);
            continue;
        }
        const rects = try arena.alloc(pdf.text.Rect, m.rects.len);
        for (rects, m.rects) |*out, r| out.* = .{ .x0 = r.x0 * size.w, .y0 = r.y0 * size.h, .x1 = r.x1 * size.w, .y1 = r.y1 * size.h };
        _ = try pdf.annot.addMarkup(&update, page, .highlight, rects, meta);
    }
    var whole: Io.Writer.Allocating = .init(arena);
    try update.write(arena, &whole.writer);
    // An update leaves the file as it was and adds to its end.
    if (!std.mem.startsWith(u8, whole.written(), job.bytes)) return error.Unexpected;
    try w.writeAll(whole.written()[job.bytes.len..]);
}

pub const Saved = union(enum) {
    /// To be written after the file's own bytes; from the `gpa` given.
    addition: []u8,
    /// Encrypted, or damaged and repaired in memory.
    cannot_update,
    failed,
};

/// What has to be appended to the document for it to hold `marks`.
pub fn addition(gpa: Allocator, bytes: []const u8, password: []const u8, marks: []const Mark) Allocator.Error!Saved {
    const r = try isolate.run(gpa, SaveJob{ .bytes = bytes, .password = password, .marks = marks }, saveWork);
    if (r.status == .exited and r.status.exited == 0 and r.output.len > 0) return .{ .addition = r.output };
    gpa.free(r.output);
    return if (r.status == .exited and r.status.exited == cannot_update) .cannot_update else .failed;
}

// ---- painting ----

pub const Look = enum { marked, noted, cursor, tab };

/// Paint `rects` onto a picture of the page. A noted mark also gets a tab in
/// the left margin; the cursor is blue. `tab` is the margin tab alone, for
/// annotations in the PDF: the renderer has drawn those already.
pub fn paint(rgba: []u8, width: u32, height: u32, rects: []const Rect, look: Look) void {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);
    const tint: [3]u8 = if (look == .cursor) .{ 150, 190, 255 } else .{ 255, 240, 90 };
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    for (rects, 0..) |r, n| {
        const x0: usize = @intFromFloat(r.x0 * w);
        const y0: usize = @intFromFloat(r.y0 * h);
        const x1: usize = @min(width, @as(usize, @intFromFloat(@ceil(r.x1 * w))));
        const y1: usize = @min(height, @as(usize, @intFromFloat(@ceil(r.y1 * h))));
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (look != .tab and x < x1) : (x += 1) {
                const px = rgba[(y * width + x) * 4 ..][0..3];
                for (px, tint) |*c, t| c.* = @intCast(@as(u16, c.*) * t / 255);
                if (look == .cursor and y + 2 >= y1) px.* = .{ 30, 90, 220 };
            }
            if ((look == .noted or look == .tab) and n == 0) {
                var m: usize = x0 -| 8;
                while (m < x0 -| 3) : (m += 1) rgba[(y * width + m) * 4 ..][0..3].* = .{ 230, 120, 0 };
            }
        }
    }
}

test "marks go to a file and come back" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const marks = [_]Mark{
        .{ .page = 0, .rects = &.{.{ .x0 = 0.125, .y0 = 0.25, .x1 = 0.5, .y1 = 0.375 }}, .quote = "a\ttab", .note = "two\nlines \\ here" },
        .{ .page = 41, .rects = &.{}, .note = "ünï" },
    };
    var out: Io.Writer.Allocating = .init(arena.allocator());
    try write(&out.writer, &marks);
    var skipped: usize = 0;
    const back = try parse(arena.allocator(), out.written(), &skipped);
    try t.expectEqual(@as(usize, 0), skipped);
    try t.expectEqual(@as(usize, 2), back.len);
    try t.expectEqual(marks[0].rects[0], back[0].rects[0]);
    try t.expectEqualStrings("a tab", back[0].quote);
    try t.expectEqualStrings(marks[0].note, back[0].note);
    try t.expectEqual(@as(u32, 41), back[1].page);
    try t.expectEqual(@as(usize, 0), back[1].rects.len);
}

test "a notes file is not trusted" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var skipped: usize = 0;
    try t.expectError(error.NotNotes, parse(arena.allocator(), "hello\n", &skipped));
    const marks = try parse(arena.allocator(), header ++ "\n0\t\t\t\n2\tnan,0,1,1\t\t\n2\t0,0,2,1\t\t\n3\t\t\tbell\x07\x1b[2J\n", &skipped);
    try t.expectEqual(@as(usize, 3), skipped);
    try t.expectEqual(@as(usize, 1), marks.len);
    try t.expectEqualStrings("bell  [2J", marks[0].note);
}

test "a line that cannot be kept whole is not understood, so the file is not written over it" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var skipped: usize = 0;
    const long: *const [max_text + 1]u8 = &@splat('x');
    const text = header ++ "\n1\t\t\tcaf\xe9 meeting\n1\t\t\t" ++ long ++ "\n1\t\t\tfine\textra\n1\t\tq\tfine\n";
    const marks = try parse(arena.allocator(), text, &skipped);
    try t.expectEqual(@as(usize, 3), skipped);
    try t.expectEqual(@as(usize, 1), marks.len);
    try t.expectEqualStrings("fine", marks[0].note);
}

test "painting tints, marks the margin and stays inside the picture" {
    const t = std.testing;
    // 20 by 10, with room after it that must not be touched.
    var big: [20 * 10 * 4 + 64]u8 = @splat(255);
    const rgba = big[0 .. 20 * 10 * 4];
    const at = struct {
        fn f(p: []const u8, x: usize, y: usize) [3]u8 {
            return p[(y * 20 + x) * 4 ..][0..3].*;
        }
    }.f;
    paint(rgba, 20, 10, &.{.{ .x0 = 0.5, .y0 = 0, .x1 = 1.5, .y1 = 0.5 }}, .noted);
    try t.expectEqual([3]u8{ 255, 240, 90 }, at(rgba, 10, 0));
    try t.expectEqual([3]u8{ 230, 120, 0 }, at(rgba, 2, 0));
    try t.expectEqual([3]u8{ 255, 255, 255 }, at(rgba, 8, 0));
    try t.expectEqual([3]u8{ 255, 255, 255 }, at(rgba, 10, 5));
    paint(rgba, 20, 10, &.{.{ .x0 = 0, .y0 = 0.5, .x1 = 0.5, .y1 = 2 }}, .cursor);
    try t.expectEqual([3]u8{ 150, 190, 255 }, at(rgba, 0, 5));
    try t.expectEqual([3]u8{ 30, 90, 220 }, at(rgba, 0, 9));
    for (big[rgba.len..]) |b| try t.expectEqual(255, b);
}
