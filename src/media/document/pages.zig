// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What a viewer needs from a PDF, each gathered in an isolated run: first the
//! page count and bookmarks, which is quick even for a long book, then the text
//! of pages as they are wanted. The child sends a small binary stream, which
//! the parent reads without trusting any length.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const isolate = @import("isolate.zig");
const input = @import("input.zig");
const book = @import("book.zig");
const book_pages = @import("book_pages.zig");

pub const Bookmark = struct {
    /// Page index, 0-based.
    page: u32,
    depth: u8,
    title: []const u8,
};

pub const Loaded = struct {
    page_count: usize,
    bookmarks: []const Bookmark,
};

const unreadable_page = "(this page could not be read)";

/// Pages `first` up to `first + count` are read; with a `count` of 0, the
/// bookmarks instead.
const Job = struct { bytes: []const u8, password: []const u8, first: usize = 0, count: usize = 0 };

/// Runs in the child. Stream: u32 page count; u32 texts, each u32 length and
/// text; u32 bookmarks, each u32 page, u8 depth, u32 length and title.
fn work(job: Job, arena: Allocator, w: *Io.Writer) u8 {
    extract(job, arena, w) catch |e| return input.code(e);
    return 0;
}

/// As `extract`, for the pages of a book.
fn extractBook(job: Job, arena: Allocator, w: *Io.Writer) !void {
    // Only the texts are asked for here; `load` measures a book by itself.
    const end = job.first +| job.count;
    try w.writeInt(u32, @intCast(end), .little);
    try w.writeInt(u32, @intCast(job.count), .little);
    // The book is opened once and each chapter laid out once.
    var reader: ?book_pages.Page.Reader = book_pages.Page.Reader.init(arena, job.bytes) catch null;
    for (job.first..end) |n| {
        var text: std.ArrayList(u8) = .empty;
        var page = if (reader) |*r| r.page(n) catch null else null;
        if (page) |*p| {
            for (try p.lines(arena)) |line| {
                if (text.items.len > 0) try text.append(arena, '\n');
                try text.appendSlice(arena, line.text);
            }
        } else try text.appendSlice(arena, unreadable_page);
        try w.writeInt(u32, @intCast(text.items.len), .little);
        try w.writeAll(text.items);
    }
    try w.writeInt(u32, 0, .little);
}

fn extract(job: Job, arena: Allocator, w: *Io.Writer) !void {
    if (book.looksLike(job.bytes)) return extractBook(job, arena, w);
    var doc = try pdf.Document.open(arena, job.bytes, .{ .password = job.password });
    const list = try pdf.pages.PageList.build(&doc);
    try w.writeInt(u32, @intCast(list.entries.len), .little);
    const first = @min(job.first, list.entries.len);
    const end = @min(first +| job.count, list.entries.len);
    try w.writeInt(u32, @intCast(end - first), .little);
    var rend = pdf.Renderer.init(&doc, .{ .graphics = false });
    for (first..end) |n| {
        var text: []const u8 = unreadable_page;
        if (pdf.pages.page(&doc, list, n)) |page| {
            if (rend.render(arena, page)) |rendered| {
                var dl = rendered;
                defer dl.deinit();
                text = std.mem.trimEnd(u8, try pdf.text.extract(arena, &dl, .reading), "\n\x0c");
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        }
        try w.writeInt(u32, @intCast(text.len), .little);
        try w.writeAll(text);
    }
    const items: []const pdf.outline.Item = if (job.count == 0) try pdf.outline.read(arena, &doc, list) else &.{};
    try w.writeInt(u32, count(items), .little);
    try writeItems(w, items, 0);
}

fn count(items: []const pdf.outline.Item) u32 {
    var n: u32 = 0;
    for (items) |it| n += 1 + count(it.children);
    return n;
}

fn writeItems(w: *Io.Writer, items: []const pdf.outline.Item, depth: u8) Io.Writer.Error!void {
    for (items) |it| {
        try w.writeInt(u32, if (it.dest) |d| @intCast(d.page) else 0, .little);
        try w.writeByte(depth);
        try w.writeInt(u32, @intCast(it.title.len), .little);
        try w.writeAll(it.title);
        try writeItems(w, it.children, depth +| 1);
    }
}

const Reply = struct {
    page_count: usize,
    texts: []const []const u8,
    bookmarks: []const Bookmark,
};

/// Read the stream `work` wrote. Slices point into `data`.
fn decode(arena: Allocator, data: []const u8) error{ Malformed, OutOfMemory }!Reply {
    var r: Io.Reader = .fixed(data);
    const page_count = r.takeInt(u32, .little) catch return error.Malformed;
    const text_count = r.takeInt(u32, .little) catch return error.Malformed;
    // Every entry takes at least 4 bytes, so a larger count is a lie. So is a
    // page count beyond the size of any file read here.
    if (text_count > data.len / 4 or text_count > page_count or page_count > input.max_bytes / 16) return error.Malformed;
    const texts = try arena.alloc([]const u8, text_count);
    for (texts) |*p| {
        const n = r.takeInt(u32, .little) catch return error.Malformed;
        p.* = r.take(n) catch return error.Malformed;
    }
    const mark_count = r.takeInt(u32, .little) catch return error.Malformed;
    if (mark_count > data.len / 9) return error.Malformed;
    const marks = try arena.alloc(Bookmark, mark_count);
    for (marks) |*m| {
        m.page = r.takeInt(u32, .little) catch return error.Malformed;
        m.depth = r.takeByte() catch return error.Malformed;
        const n = r.takeInt(u32, .little) catch return error.Malformed;
        m.title = r.take(n) catch return error.Malformed;
        if (m.page >= page_count) m.page = 0;
    }
    return .{ .page_count = page_count, .texts = texts, .bookmarks = marks };
}

pub const Outcome = union(enum) {
    loaded: Loaded,
    needs_password,
    /// A message saying why not.
    failed: []const u8,
};

/// Open a document. What is returned lives in `arena`.
pub fn load(gpa: Allocator, arena: Allocator, bytes: []const u8, password: []const u8) Allocator.Error!Outcome {
    if (book.looksLike(bytes)) {
        const measured = try book_pages.measure(gpa, arena, bytes) orelse return .{ .failed = "not a PDF file, or a book that cannot be read" };
        const marks = try arena.alloc(Bookmark, measured.bookmarks.len);
        for (marks, measured.bookmarks) |*m, from| m.* = .{ .page = from.page, .depth = from.depth, .title = from.title };
        return .{ .loaded = .{ .page_count = measured.page_count, .bookmarks = marks } };
    }
    const r = try isolate.run(gpa, Job{ .bytes = bytes, .password = password }, work);
    defer gpa.free(r.output);
    switch (r.status) {
        .exited => |c| switch (c) {
            0 => {},
            input.needs_password => return .needs_password,
            input.not_pdf => return .{ .failed = "not a PDF file" },
            input.unsupported_encryption => return .{ .failed = "encrypted in a way that is not supported" },
            input.out_of_memory => return .{ .failed = "out of memory" },
            else => return .{ .failed = "damaged or too complex to read" },
        },
        .crashed => return .{ .failed = "could not be parsed (the parser stopped)" },
        .too_much_output => return .{ .failed = "too large to view" },
    }
    const copy = try arena.dupe(u8, r.output);
    const reply = decode(arena, copy) catch |e| switch (e) {
        error.Malformed => return .{ .failed = "could not be read" },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .loaded = .{ .page_count = reply.page_count, .bookmarks = reply.bookmarks } };
}

/// Fill the empty entries of `into`, which has one for every page, with the
/// text of pages `first` up to `first + wanted`, kept in `arena`. A page that
/// cannot be read gets a line saying so, so it is not tried again.
pub fn fetch(gpa: Allocator, arena: Allocator, bytes: []const u8, password: []const u8, first: usize, wanted: usize, into: []?[]const u8) Allocator.Error!void {
    const end = @min(first +| wanted, into.len);
    var from = first;
    while (from < end and into[from] != null) from += 1;
    if (from >= end) return;
    const r = try isolate.run(gpa, Job{ .bytes = bytes, .password = password, .first = from, .count = end - from }, work);
    defer gpa.free(r.output);
    if (r.status == .exited and r.status.exited == 0) {
        const copy = try arena.dupe(u8, r.output);
        if (decode(arena, copy)) |reply| {
            for (reply.texts, 0..) |text, i| {
                if (from + i < end and into[from + i] == null) into[from + i] = text;
            }
        } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    } else if (end - from > 1) {
        // One bad page must not lose the others read with it.
        for (from..end) |n| try fetch(gpa, arena, bytes, password, n, 1, into);
        return;
    }
    for (into[from..end]) |*p| {
        if (p.* == null) p.* = unreadable_page;
    }
}

test "decode refuses truncated streams and impossible counts" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = "\x01\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00hi\x01\x00\x00\x00\x07\x00\x00\x00\x01\x01\x00\x00\x00x";
    const got = try decode(a, good);
    try t.expectEqual(@as(usize, 1), got.page_count);
    try t.expectEqualStrings("hi", got.texts[0]);
    try t.expectEqual(@as(u32, 0), got.bookmarks[0].page); // out of range
    try t.expectEqualStrings("x", got.bookmarks[0].title);
    for (0..good.len) |n| try t.expectError(error.Malformed, decode(a, good[0..n]));
    try t.expectError(error.Malformed, decode(a, "\xff\xff\xff\xff\x00\x00\x00\x00"));
    try t.expectError(error.Malformed, decode(a, "\x01\x00\x00\x00\x02\x00\x00\x00"));
}
