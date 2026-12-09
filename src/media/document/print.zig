// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The page count of a PDF and, if asked, the text of a range of its pages,
//! ready to print. Gathered in a child process (decision 0009).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const isolate = @import("isolate.zig");
const input = @import("input.zig");
const safe = @import("text.zig");
const Range = @import("search.zig").Range;
const book = @import("book.zig");

pub const Job = struct {
    bytes: []const u8,
    password: []const u8,
    range: Range = .{},
    /// Write the text of the pages, not only their number.
    text: bool = false,
    /// End each page with a form feed, as for a pipe; otherwise put a blank
    /// line between pages, as for reading.
    form_feed: bool = false,
    /// Take EPUB books too, with chapters for pages.
    books: bool = false,
    /// Break the lines of a book at this many characters; 0 does not.
    width: usize = 0,
};

/// Child exit code beside those of `input`: some page could not be read.
pub const page_failed: u8 = 1;

/// Runs in the child. Writes the page count on a line of its own, then the
/// text asked for, with control characters made harmless.
fn work(job: Job, arena: Allocator, w: *Io.Writer) u8 {
    const all = extract(job, arena, w) catch |e| return input.code(e);
    return if (all) 0 else page_failed;
}

fn extract(job: Job, arena: Allocator, w: *Io.Writer) !bool {
    if (job.books and book.looksLike(job.bytes)) return extractBook(job, arena, w);
    var doc = try pdf.Document.open(arena, job.bytes, .{ .password = job.password });
    const list = try pdf.pages.PageList.build(&doc);
    try w.print("{d}\n", .{list.entries.len});
    if (!job.text) return true;
    var rend = pdf.Renderer.init(&doc, .{ .graphics = false });
    var all = true;
    const first = job.range.first - 1;
    const end = @min(job.range.last, list.entries.len);
    var n = first;
    while (n < end) : (n += 1) {
        if (n > first and !job.form_feed) try w.writeByte('\n');
        read: {
            const page = pdf.pages.page(&doc, list, n) orelse break :read;
            var dl = rend.render(arena, page) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                break :read;
            };
            defer dl.deinit();
            try writeLines(w, try pdf.text.extract(arena, &dl, .reading));
            if (job.form_feed) try w.writeByte('\x0c');
            continue;
        }
        all = false;
        if (job.form_feed) try w.writeByte('\x0c');
    }
    return all;
}

fn extractBook(job: Job, arena: Allocator, w: *Io.Writer) !bool {
    var b = try book.Book.open(arena, job.bytes);
    try w.print("{d}\n", .{b.chapters.len});
    if (!job.text) return true;
    var all = true;
    const first = job.range.first - 1;
    var n = first;
    while (n < @min(job.range.last, b.chapters.len)) : (n += 1) {
        if (n > first and !job.form_feed) try w.writeByte('\n');
        if (b.paragraphs(arena, n)) |paragraphs| {
            for (paragraphs, 0..) |paragraph, i| {
                if (i > 0 and !(paragraph.tight and paragraphs[i - 1].tight)) try w.writeByte('\n');
                try book.writeWrapped(w, paragraph.text, job.width);
            }
        } else |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            all = false;
        }
        if (job.form_feed) try w.writeByte('\x0c');
    }
    return all;
}

/// `text` line by line, without the empty lines and form feed at its end.
fn writeLines(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    const body = std.mem.trimEnd(u8, text, "\n\x0c");
    if (body.len == 0) return;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        try safe.writeSafe(w, line);
        try w.writeByte('\n');
    }
}

pub const Result = struct {
    status: isolate.Status,
    pages: usize,
    text: []const u8,
    /// The whole reply, which `text` points into.
    reply: []u8,

    pub fn deinit(r: Result, gpa: Allocator) void {
        gpa.free(r.reply);
    }
};

/// `pages` and `text` are empty when the status says the child failed.
pub fn run(gpa: Allocator, job: Job) Allocator.Error!Result {
    const r = try isolate.run(gpa, job, work);
    var result: Result = .{ .status = r.status, .pages = 0, .text = "", .reply = r.output };
    if (r.status != .exited or r.status.exited > page_failed) return result;
    const nl = std.mem.indexOfScalar(u8, r.output, '\n') orelse return result;
    result.pages = std.fmt.parseInt(usize, r.output[0..nl], 10) catch 0;
    result.text = r.output[nl + 1 ..];
    return result;
}

test "lines are made safe and trailing blanks dropped" {
    var buf: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeLines(&w, "a\x1b]0;x\x07\n\nb\n\n\x0c");
    try writeLines(&w, "\n\x0c");
    try std.testing.expectEqualStrings("a?]0;x?\n\nb\n", w.buffered());
}
