// SPDX-License-Identifier: GPL-2.0-or-later
//! Everything a text viewer needs from a PDF, gathered in one isolated run:
//! the text of every page and the bookmarks. The child sends it back as a
//! small binary stream, which the parent reads without trusting any length.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const isolate = @import("isolate.zig");
const input = @import("input.zig");

pub const Bookmark = struct {
    /// Page index, 0-based.
    page: u32,
    depth: u8,
    title: []const u8,
};

pub const Loaded = struct {
    pages: []const []const u8,
    bookmarks: []const Bookmark,
};

const unreadable_page = "(this page could not be read)";

const Job = struct { bytes: []const u8, password: []const u8 };

/// Runs in the child. Stream: u32 page count; per page u32 length and text;
/// u32 bookmark count; per bookmark u32 page, u8 depth, u32 length and title.
fn work(job: Job, arena: Allocator, w: *Io.Writer) u8 {
    extract(job, arena, w) catch |e| return input.code(e);
    return 0;
}

fn extract(job: Job, arena: Allocator, w: *Io.Writer) !void {
    var doc = try pdf.Document.open(arena, job.bytes, .{ .password = job.password });
    const list = try pdf.pages.PageList.build(&doc);
    var rend = pdf.Renderer.init(&doc, .{ .graphics = false });
    try w.writeInt(u32, @intCast(list.entries.len), .little);
    for (0..list.entries.len) |n| {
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
    const items = try pdf.outline.read(arena, &doc, list);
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

/// Read the stream `work` wrote. Slices point into `data`.
pub fn decode(arena: Allocator, data: []const u8) error{ Malformed, OutOfMemory }!Loaded {
    var r: Io.Reader = .fixed(data);
    const page_count = r.takeInt(u32, .little) catch return error.Malformed;
    // Every entry takes at least 4 bytes, so a larger count is a lie.
    if (page_count > data.len / 4) return error.Malformed;
    const pages = try arena.alloc([]const u8, page_count);
    for (pages) |*p| {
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
    return .{ .pages = pages, .bookmarks = marks };
}

pub const Outcome = union(enum) {
    loaded: Loaded,
    needs_password,
    /// A message saying why not.
    failed: []const u8,
};

/// Read a document. What is returned lives in `arena`.
pub fn load(gpa: Allocator, arena: Allocator, bytes: []const u8, password: []const u8) Allocator.Error!Outcome {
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
    return .{ .loaded = decode(arena, copy) catch |e| switch (e) {
        error.Malformed => return .{ .failed = "could not be read" },
        error.OutOfMemory => return error.OutOfMemory,
    } };
}

test "decode refuses truncated streams and impossible counts" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = "\x01\x00\x00\x00\x02\x00\x00\x00hi\x01\x00\x00\x00\x07\x00\x00\x00\x01\x01\x00\x00\x00x";
    const got = try decode(a, good);
    try t.expectEqualStrings("hi", got.pages[0]);
    try t.expectEqual(@as(u32, 0), got.bookmarks[0].page); // out of range
    try t.expectEqualStrings("x", got.bookmarks[0].title);
    for (0..good.len) |n| try t.expectError(error.Malformed, decode(a, good[0..n]));
    try t.expectError(error.Malformed, decode(a, "\xff\xff\xff\xff"));
}
