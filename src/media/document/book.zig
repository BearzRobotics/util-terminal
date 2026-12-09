// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! EPUB books, read with ebook-zig (decision 0015). A book has no fixed pages:
//! the chapters, in reading order, take their place. Like the PDF code, call
//! this only inside `isolate.run`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const ebook = @import("ebook");
const safe = @import("text.zig");
const pipeline = @import("../../pipeline.zig");

/// Whether `bytes` could be a book: a ZIP archive, which no PDF is.
pub fn looksLike(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "PK\x03\x04");
}

pub const Book = struct {
    publication: ebook.Publication,
    /// The content documents in reading order, as resource numbers.
    chapters: []const u32,

    /// Everything comes from `arena`; there is nothing else to free. `bytes`
    /// must live as long.
    pub fn open(arena: Allocator, bytes: []const u8) error{ OutOfMemory, NotPdf, Unreadable }!Book {
        const publication = ebook.Publication.open(arena, bytes, .{}, null) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // A ZIP file that is no publication.
            else => return if (std.mem.indexOf(u8, bytes[0..@min(bytes.len, 256)], "application/epub+zip") == null) error.NotPdf else error.Unreadable,
        };
        if (publication.format != .epub) return error.NotPdf;
        var chapters: std.ArrayList(u32) = .empty;
        for (publication.sections) |section| {
            if (section.document) |d| try chapters.append(arena, d);
        }
        return .{ .publication = publication, .chapters = chapters.items };
    }

    /// The first contents entry that leads into chapter `n`, or "".
    pub fn title(b: *const Book, n: usize) []const u8 {
        return find(b.publication.toc, b.chapters[n]) orelse "";
    }

    fn find(nodes: []const ebook.publication.Node, resource: u32) ?[]const u8 {
        for (nodes) |node| {
            if (node.target) |t| if (t.resource == resource) return node.label;
            if (find(node.children, resource)) |label| return label;
        }
        return null;
    }

    pub const Paragraph = struct {
        text: []const u8,
        /// A list item or table row, which follows the one before closely.
        tight: bool,
    };

    /// The text of chapter `n`. Soft hyphens are left out, notes the book
    /// hides are skipped, and a picture stands as its description.
    pub fn paragraphs(b: *Book, arena: Allocator, n: usize) error{ OutOfMemory, Unreadable }![]const Paragraph {
        const blocks = b.publication.blocks(arena, b.chapters[n], null) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.Unreadable;
        var out: std.ArrayList(Paragraph) = .empty;
        for (blocks.blocks) |block| {
            if (block.note) |note| if (blocks.notes[note].hidden) continue;
            const text = if (block.image) |image| blk: {
                if (image.alt.len == 0) continue;
                break :blk try std.fmt.allocPrint(arena, "[{s}]", .{image.alt});
            } else try std.mem.replaceOwned(u8, arena, blocks.text[block.start..block.end], "\u{ad}", "");
            if (std.mem.trim(u8, text, " \t\n").len == 0) continue;
            try out.append(arena, .{ .text = text, .tight = block.kind == .list_item or block.kind == .table_row });
        }
        return out.items;
    }
};

/// Print `text` safely, broken at spaces to at most `width` characters; a
/// width of 0 keeps each line whole. A word longer than the width is not cut.
pub fn writeWrapped(w: *Io.Writer, text: []const u8, width: usize) Io.Writer.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var rest = line;
        while (width > 0) {
            // The last space at or before the width, else the first after it.
            var count: usize = 0;
            var space: ?usize = null;
            var long = false;
            for (rest, 0..) |c, i| {
                if (c & 0xc0 == 0x80) continue;
                if (c == ' ' and i > 0) space = i;
                count += 1;
                if (count > width and space != null) {
                    long = true;
                    break;
                }
            }
            if (!long) break;
            try safe.writeSafe(w, rest[0..space.?]);
            try w.writeByte('\n');
            rest = rest[space.? + 1 ..];
        }
        try safe.writeSafe(w, rest);
        try w.writeByte('\n');
    }
}

pub const Info = struct {
    titles: []const []const u8,
    authors: []const []const u8,
    languages: []const []const u8,
    subjects: []const []const u8,
    publisher: []const u8,
    date: []const u8,
    identifier: []const u8,
    chapters: usize,
    contents: usize,
    size: u64,
};

pub fn info(arena: Allocator, bytes: []const u8) !Info {
    const b = try Book.open(arena, bytes);
    const m = b.publication.metadata;
    var authors: std.ArrayList([]const u8) = .empty;
    for (m.contributors) |c| if (c.creator) try authors.append(arena, c.name);
    return .{
        .titles = m.titles,
        .authors = authors.items,
        .languages = m.languages,
        .subjects = m.subjects,
        .publisher = m.publisher,
        .date = m.date,
        .identifier = m.identifier,
        .chapters = b.chapters.len,
        .contents = entries(b.publication.toc),
        .size = bytes.len,
    };
}

fn entries(nodes: []const ebook.publication.Node) usize {
    var n: usize = nodes.len;
    for (nodes) |node| n += entries(node.children);
    return n;
}

pub fn writeInfo(w: *Io.Writer, path: []const u8, i: Info) Io.Writer.Error!void {
    try field(w, "file", path);
    try field(w, "format", "EPUB");
    if (i.titles.len > 0) try field(w, "title", i.titles[0]);
    for (i.authors) |a| try field(w, "author", a);
    for (i.languages) |l| try field(w, "language", l);
    try field(w, "publisher", i.publisher);
    try field(w, "date", i.date);
    for (i.subjects) |s| try field(w, "subject", s);
    try field(w, "identifier", i.identifier);
    try w.print("chapters:     {d}\ncontents:     {d} entries\nfile size:    {d} bytes\n", .{ i.chapters, i.contents, i.size });
}

fn field(w: *Io.Writer, label: []const u8, value: []const u8) Io.Writer.Error!void {
    if (value.len == 0) return;
    try w.print("{s}:", .{label});
    try w.splatByteAll(' ', 13 -| label.len);
    try safe.writeSafe(w, value);
    try w.writeByte('\n');
}

pub fn writeInfoJson(w: *Io.Writer, path: []const u8, i: Info) Io.Writer.Error!void {
    return writeInfoJsonWith(w, path, i, null);
}

pub fn writeInfoJsonWith(w: *Io.Writer, path: []const u8, i: Info, entries: ?[]const @import("../meta.zig").Entry) Io.Writer.Error!void {
    try w.writeByte('{');
    try pipeline.writePath(w, path);
    try w.writeAll(",\"format\":\"epub\",\"title\":");
    if (i.titles.len > 0) try core.json.writeString(w, i.titles[0]) else try w.writeAll("null");
    inline for (.{ "authors", "languages", "subjects" }) |name| {
        try w.writeAll(",\"" ++ name ++ "\":[");
        for (@field(i, name), 0..) |value, n| {
            if (n > 0) try w.writeByte(',');
            try core.json.writeString(w, value);
        }
        try w.writeByte(']');
    }
    inline for (.{ "publisher", "date", "identifier" }) |name| {
        try w.writeAll(",\"" ++ name ++ "\":");
        const v: []const u8 = @field(i, name);
        if (v.len == 0) try w.writeAll("null") else try core.json.writeString(w, v);
    }
    try w.print(",\"chapters\":{d},\"contents\":{d},\"size\":{d}", .{ i.chapters, i.contents, i.size });
    if (entries) |m| {
        try w.writeAll(",\"metadata\":");
        try @import("../meta.zig").writeJson(w, m);
    }
    try w.writeByte('}');
}

test "wrapping breaks at spaces and keeps long words" {
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeWrapped(&w, "one two three\nabcdefghij k", 7);
    try std.testing.expectEqualStrings("one two\nthree\nabcdefghij\nk\n", w.buffered());
    w = Io.Writer.fixed(&buf);
    try writeWrapped(&w, "one two three", 0);
    try std.testing.expectEqualStrings("one two three\n", w.buffered());
}
