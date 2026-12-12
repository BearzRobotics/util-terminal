// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! An EPUB book laid out as pages of one fixed size, for the viewer: drawn by
//! pdfrender-zig's `ebookrender` (decision 0015). The size is fixed so that a
//! page number, and a mark on a page, mean the same from run to run.
//!
//! The functions that take a writer or an arena of their own run inside
//! `isolate.run`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const canvas = @import("canvas");
const imgcodec = @import("imgcodec");
const render = @import("ebookrender");
const book = @import("book.zig");
const isolate = @import("isolate.zig");

/// The page, in points.
pub const width: f64 = 420;
pub const height: f64 = 600;
const options: render.Options = .{ .width = width, .height = height, .margin = 36, .font_size = 13 };

const max_pages = 100_000;
const max_bookmarks = 10_000;

// How many pages each chapter of the open book takes. Filled by `measure` in
// the parent and inherited by every child made afterwards.
var counted: []const u32 = &.{};
var counted_for: usize = 0;

fn measuring() *canvas.Context {
    return canvas.Context.create(canvas.Surface.imageCreate(.argb32, 8, 8));
}

/// One chapter laid out. Everything comes from `arena`.
const Chapter = struct {
    blocks: *render.Blocks,
    layout: render.Layout,

    fn of(arena: Allocator, cr: *canvas.Context, b: *book.Book, n: usize) !Chapter {
        const blocks = try arena.create(render.Blocks);
        blocks.* = try b.publication.blocks(arena, b.chapters[n], null);
        return .{ .blocks = blocks, .layout = try render.layout(arena, cr, &b.publication, blocks, options) };
    }
};

pub const Bookmark = struct { page: u32, depth: u8, title: []const u8 };

pub const Measured = struct {
    page_count: usize,
    bookmarks: []const Bookmark,
};

const Contents = struct {
    arena: Allocator,
    b: *book.Book,
    /// By chapter: its first page, and itself laid out.
    starts: []const u32,
    chapters: []const ?Chapter,
    list: std.ArrayList(Bookmark) = .empty,

    fn add(c: *Contents, nodes: anytype, depth: u8) Allocator.Error!void {
        for (nodes) |node| {
            if (c.list.items.len == max_bookmarks) return;
            if (node.target) |target| {
                for (c.b.chapters, 0..) |resource, n| {
                    if (resource != target.resource) continue;
                    var page = c.starts[n];
                    if (c.chapters[n]) |chapter| if (chapter.blocks.anchor(target.fragment)) |at| {
                        page += @intCast(chapter.layout.pageOf(at));
                    };
                    try c.list.append(c.arena, .{ .page = page, .depth = depth, .title = node.label });
                    break;
                }
            }
            if (depth < 16) try c.add(node.children, depth + 1);
        }
    }
};

/// Child: u32 chapters, each its u32 page count; u32 bookmarks, each u32
/// page, u8 depth, u32 length and title.
fn measureWork(bytes: []const u8, arena: Allocator, w: *Io.Writer) u8 {
    measureBook(bytes, arena, w) catch return 1;
    return 0;
}

fn measureBook(bytes: []const u8, arena: Allocator, w: *Io.Writer) !void {
    var b = try book.Book.open(arena, bytes);
    const cr = measuring();
    const starts = try arena.alloc(u32, b.chapters.len);
    const chapters = try arena.alloc(?Chapter, b.chapters.len);
    var total: u32 = 0;
    try w.writeInt(u32, @intCast(b.chapters.len), .little);
    for (starts, chapters, 0..) |*start, *chapter, n| {
        start.* = total;
        // A chapter that cannot be read is one empty page.
        chapter.* = Chapter.of(arena, cr, &b, n) catch null;
        const pages: u32 = if (chapter.*) |c| @intCast(@min(c.layout.pageCount(), max_pages)) else 1;
        total +|= pages;
        try w.writeInt(u32, pages, .little);
    }
    var contents: Contents = .{ .arena = arena, .b = &b, .starts = starts, .chapters = chapters };
    try contents.add(b.publication.toc, 0);
    try w.writeInt(u32, @intCast(contents.list.items.len), .little);
    for (contents.list.items) |mark| {
        try w.writeInt(u32, mark.page, .little);
        try w.writeByte(mark.depth);
        try w.writeInt(u32, @intCast(mark.title.len), .little);
        try w.writeAll(mark.title);
    }
}

/// Lay out the whole book once, in a child, and remember where its chapters
/// fall. Null if it cannot be read. The result is from `arena`.
pub fn measure(gpa: Allocator, arena: Allocator, bytes: []const u8) Allocator.Error!?Measured {
    const r = try isolate.run(gpa, bytes, measureWork);
    defer gpa.free(r.output);
    if (r.status != .exited or r.status.exited != 0) return null;
    var in: Io.Reader = .fixed(try arena.dupe(u8, r.output));
    const chapters = in.takeInt(u32, .little) catch return null;
    if (chapters > r.output.len / 4) return null;
    const pages = std.heap.page_allocator.alloc(u32, chapters) catch return error.OutOfMemory;
    var total: usize = 0;
    for (pages) |*p| {
        p.* = in.takeInt(u32, .little) catch return null;
        total += p.*;
        if (total > max_pages) return null;
    }
    const count = in.takeInt(u32, .little) catch return null;
    if (count > max_bookmarks) return null;
    const marks = try arena.alloc(Bookmark, count);
    for (marks) |*m| {
        m.page = in.takeInt(u32, .little) catch return null;
        m.depth = in.takeByte() catch return null;
        const len = in.takeInt(u32, .little) catch return null;
        m.title = in.take(len) catch return null;
        if (m.page >= total) m.page = 0;
    }
    if (counted.len > 0) std.heap.page_allocator.free(counted);
    counted = pages;
    counted_for = @intFromPtr(bytes.ptr);
    return .{ .page_count = total, .bookmarks = marks };
}

pub const Word = struct {
    /// Fractions of the page, from its top left corner.
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    text: []const u8,
};

pub const Line = struct {
    text: []const u8,
    words: []const Word,
};

/// A page ready to be read or drawn.
pub const Page = struct {
    layout: render.Layout,
    local: usize,
    cr: *canvas.Context,

    /// Page `index` of the book. Everything comes from `arena`.
    pub fn open(arena: Allocator, bytes: []const u8, index: usize) !Page {
        var r = try Reader.init(arena, bytes);
        return r.page(index);
    }

    /// A book opened once for any number of its pages: a chapter is laid out
    /// once however many of its pages are taken, and the page count of a
    /// chapter once however many pages come after it.
    pub const Reader = struct {
        arena: Allocator,
        b: *book.Book,
        cr: *canvas.Context,
        known: bool,
        /// Pages by chapter, as far as they are known (0: not yet).
        pages: []usize,
        /// The chapter laid out last, and which it was.
        last: ?Chapter = null,
        last_n: usize = 0,

        pub fn init(arena: Allocator, bytes: []const u8) !Reader {
            const b = try arena.create(book.Book);
            b.* = try book.Book.open(arena, bytes);
            const known = counted_for == @intFromPtr(bytes.ptr) and counted.len == b.chapters.len;
            const pages = try arena.alloc(usize, b.chapters.len);
            for (pages, 0..) |*p, n| p.* = if (known) counted[n] else 0;
            return .{ .arena = arena, .b = b, .cr = measuring(), .known = known, .pages = pages };
        }

        /// The chapter `n` laid out, from the last one when it is the same.
        fn chapter(r: *Reader, n: usize) !Chapter {
            if (r.last) |c| if (r.last_n == n) return c;
            const c = try Chapter.of(r.arena, r.cr, r.b, n);
            r.last = c;
            r.last_n = n;
            r.pages[n] = c.layout.pageCount();
            return c;
        }

        pub fn page(r: *Reader, index: usize) !Page {
            var first: usize = 0;
            for (0..r.b.chapters.len) |n| {
                var pages = r.pages[n];
                // Without the counts every chapter before has to be laid out.
                if (pages == 0) pages = if (r.chapter(n)) |c| c.layout.pageCount() else |_| blk: {
                    r.pages[n] = 1;
                    break :blk 1;
                };
                if (index < first + pages) {
                    const found = try r.chapter(n);
                    return .{ .layout = found.layout, .local = @min(index - first, found.layout.pageCount() - 1), .cr = r.cr };
                }
                first += pages;
            }
            return error.NoSuchPage;
        }
    };

    /// The lines of the page, each with its words and where they are.
    pub fn lines(p: *Page, arena: Allocator) ![]const Line {
        const l = &p.layout;
        const page = l.pages[p.local];
        var out: std.ArrayList(Line) = .empty;
        for (l.items[page.first..][0..page.count]) |item| {
            if (item.what != .line) continue;
            const line = item.what.line;
            var words: std.ArrayList(Word) = .empty;
            var text: std.ArrayList(u8) = .empty;
            const pieces = l.pieces[line.first..][0..line.count];
            if (pieces.len == 0) continue;
            const source = l.blocks.text;
            var at: usize = pieces[0].start;
            const end: usize = pieces[pieces.len - 1].end;
            while (at < end) {
                while (at < end and std.ascii.isWhitespace(source[at])) at += 1;
                var stop = at;
                while (stop < end and !std.ascii.isWhitespace(source[stop])) stop += 1;
                if (stop == at) break;
                var boxes: [1]render.Rect = undefined;
                if (l.rects(p.cr, p.local, @intCast(at), @intCast(stop), &boxes) == 1) {
                    const r = boxes[0];
                    const word = try std.mem.replaceOwned(u8, arena, source[at..stop], "\u{ad}", "");
                    if (text.items.len > 0) try text.append(arena, ' ');
                    try text.appendSlice(arena, word);
                    try words.append(arena, .{
                        .x0 = fraction(r.x, width),
                        .y0 = fraction(r.y, height),
                        .x1 = fraction(r.x + r.w, width),
                        .y1 = fraction(r.y + r.h, height),
                        .text = word,
                    });
                }
                at = stop;
            }
            if (words.items.len > 0) try out.append(arena, .{ .text = text.items, .words = words.items });
        }
        return out.items;
    }

    /// Draw the page on `cr`, `scale` pixels to the point.
    pub fn draw(p: *Page, cr: *canvas.Context, scale: f64) void {
        // This process may be lost, so images are decoded in it.
        imgcodec.isolate_decoding = false;
        cr.scale(scale, scale);
        p.layout.draw(cr, p.local);
    }
};

fn fraction(v: f64, of: f64) f32 {
    return @floatCast(std.math.clamp(v / of, 0, 1));
}
