// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Search the text of a PDF, line by line in reading order. Call inside
//! `isolate.run`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const pdf = @import("pdf");
const book = @import("book.zig");

pub const Syntax = enum { basic, extended, fixed };

/// A compiled pattern. Compile it before any document is opened, so a bad
/// pattern is one usage error.
pub const Pattern = struct {
    text: []const u8,
    ignore_case: bool,
    compiled: ?core.posixre.Compiled = null,

    pub fn init(gpa: Allocator, text: []const u8, syntax: Syntax, ignore_case: bool) error{ OutOfMemory, BadPattern }!Pattern {
        var p: Pattern = .{ .text = text, .ignore_case = ignore_case };
        if (syntax != .fixed) p.compiled = try core.posixre.compileFull(gpa, text, syntax == .extended, ignore_case, false, .{ .utf8 = true });
        return p;
    }

    pub fn deinit(p: *Pattern, gpa: Allocator) void {
        if (p.compiled) |*c| c.deinit(gpa);
    }
};

/// Finds matches of one pattern; keeps the engine's working memory.
pub const Finder = struct {
    pattern: *const Pattern,
    engine: ?core.posixre.Finder = null,

    pub fn init(arena: Allocator, pattern: *const Pattern) !Finder {
        var f: Finder = .{ .pattern = pattern };
        if (pattern.compiled) |*c| f.engine = try core.posixre.Finder.init(arena, c);
        return f;
    }

    /// The first match in `line`, as byte offsets.
    pub fn find(f: *Finder, line: []const u8) ?[2]usize {
        if (f.engine) |*e| {
            // A pattern too costly for this line counts as no match.
            const m = (e.find(line, 0) catch return null) orelse return null;
            return .{ m.start(), m.end() };
        }
        const needle = f.pattern.text;
        const at = (if (f.pattern.ignore_case)
            std.ascii.findIgnoreCase(line, needle)
        else
            std.mem.indexOf(u8, line, needle)) orelse return null;
        return .{ at, at + needle.len };
    }
};

pub const Match = struct {
    /// 1-based page and line within the page.
    page: usize,
    line: usize,
    /// The page's own label ("iv", "A-3") when the document gives labels.
    label: []const u8,
    text: []const u8,
    /// First match within `text`, in bytes.
    start: usize,
    end: usize,
};

pub const Range = struct {
    first: usize = 1,
    last: usize = std.math.maxInt(usize),

    /// "N", "N-M", "N-" or "-M", counting from 1.
    pub fn parse(s: []const u8) ?Range {
        var r: Range = .{};
        if (std.mem.indexOfScalar(u8, s, '-')) |dash| {
            if (s.len == 1) return null;
            if (dash > 0) r.first = std.fmt.parseInt(usize, s[0..dash], 10) catch return null;
            if (dash + 1 < s.len) r.last = std.fmt.parseInt(usize, s[dash + 1 ..], 10) catch return null;
        } else {
            r.first = std.fmt.parseInt(usize, s, 10) catch return null;
            r.last = r.first;
        }
        return if (r.first >= 1 and r.last >= r.first) r else null;
    }
};

pub const Report = struct {
    /// Pages whose text could not be read.
    failed_pages: usize = 0,
};

/// Call `sink.match(Match)` for every matching line of `range`; it returns
/// false to stop.
pub fn search(arena: Allocator, bytes: []const u8, password: []const u8, pattern: *const Pattern, range: Range, invert: bool, sink: anytype) !Report {
    if (book.looksLike(bytes)) return searchBook(arena, bytes, pattern, range, invert, sink);
    var doc = try pdf.Document.open(arena, bytes, .{ .password = password });
    const list = try pdf.pages.PageList.build(&doc);
    const labels = try pdf.labels.read(arena, &doc);
    var rend = pdf.Renderer.init(&doc, .{ .graphics = false });
    var finder = try Finder.init(arena, pattern);
    var report: Report = .{};

    var n: usize = range.first - 1;
    while (n < list.entries.len and n < range.last) : (n += 1) {
        const page = pdf.pages.page(&doc, list, n) orelse continue;
        var dl = rend.render(arena, page) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            report.failed_pages += 1;
            continue;
        };
        defer dl.deinit();
        const text = try pdf.text.extract(arena, &dl, .reading);
        var label: []const u8 = "";
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n\x0c"), '\n');
        var number: usize = 0;
        while (lines.next()) |line| {
            number += 1;
            const found = finder.find(line);
            if ((found != null) == invert) continue;
            if (label.len == 0) label = try labels.label(arena, n);
            const at = found orelse .{ 0, 0 };
            if (!sink.match(Match{ .page = n + 1, .line = number, .label = label, .text = line, .start = at[0], .end = at[1] })) return report;
        }
    }
    return report;
}

/// As `search`, with chapters for pages and the chapter's title as the label.
fn searchBook(arena: Allocator, bytes: []const u8, pattern: *const Pattern, range: Range, invert: bool, sink: anytype) !Report {
    var b = try book.Book.open(arena, bytes);
    var finder = try Finder.init(arena, pattern);
    var report: Report = .{};
    var n: usize = range.first - 1;
    while (n < b.chapters.len and n < range.last) : (n += 1) {
        const paragraphs = b.paragraphs(arena, n) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            report.failed_pages += 1;
            continue;
        };
        var number: usize = 0;
        for (paragraphs) |paragraph| {
            var lines = std.mem.splitScalar(u8, paragraph.text, '\n');
            while (lines.next()) |line| {
                number += 1;
                const found = finder.find(line);
                if ((found != null) == invert) continue;
                const at = found orelse .{ 0, 0 };
                if (!sink.match(Match{ .page = n + 1, .line = number, .label = b.title(n), .text = line, .start = at[0], .end = at[1] })) return report;
            }
        }
    }
    return report;
}

test "page ranges" {
    const t = std.testing;
    try t.expectEqual(Range{ .first = 3, .last = 3 }, Range.parse("3").?);
    try t.expectEqual(Range{ .first = 2, .last = 5 }, Range.parse("2-5").?);
    try t.expectEqual(@as(usize, 4), Range.parse("4-").?.first);
    try t.expectEqual(@as(usize, 7), Range.parse("-7").?.last);
    for ([_][]const u8{ "", "-", "0", "5-2", "a", "1-b" }) |bad| try t.expect(Range.parse(bad) == null);
}

test "fixed, basic and extended patterns" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const cases = [_]struct { p: []const u8, s: Syntax, i: bool, line: []const u8, want: ?[2]usize }{
        .{ .p = "a.c", .s = .fixed, .i = false, .line = "abc a.c", .want = .{ 4, 7 } },
        .{ .p = "ABC", .s = .fixed, .i = true, .line = "xabc", .want = .{ 1, 4 } },
        .{ .p = "a.c", .s = .basic, .i = false, .line = "xabc", .want = .{ 1, 4 } },
        .{ .p = "(ab)+", .s = .extended, .i = false, .line = "xababx", .want = .{ 1, 5 } },
        // Only in basic syntax are `+` and `(` plain characters.
        .{ .p = "a+", .s = .basic, .i = false, .line = "aaa a+", .want = .{ 4, 6 } },
        .{ .p = "(ab)", .s = .basic, .i = false, .line = "ab (ab)", .want = .{ 3, 7 } },
        .{ .p = "a+", .s = .extended, .i = false, .line = "aaa a+", .want = .{ 0, 3 } },
        .{ .p = "zzz", .s = .extended, .i = false, .line = "abc", .want = null },
    };
    for (cases) |c| {
        var p = try Pattern.init(arena.allocator(), c.p, c.s, c.i);
        var f = try Finder.init(arena.allocator(), &p);
        try t.expectEqual(c.want, f.find(c.line));
    }
}
