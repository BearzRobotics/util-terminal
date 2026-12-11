// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What a PDF says about itself, read with pdf-zig. Everything here is a claim
//! made by the file. Call it inside `isolate.run`.

const std = @import("std");
const pipeline = @import("../../pipeline.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const pdf = @import("pdf");
const safe = @import("text.zig");
const meta = @import("../meta.zig");

pub const Info = struct {
    version: []const u8 = "",
    pages: usize = 0,
    /// Size of the first page as displayed, in points.
    page_width: f64 = 0,
    page_height: f64 = 0,
    /// Whether another page has a different size.
    sizes_vary: bool = false,
    title: []const u8 = "",
    author: []const u8 = "",
    subject: []const u8 = "",
    keywords: []const u8 = "",
    creator: []const u8 = "",
    producer: []const u8 = "",
    created: []const u8 = "",
    modified: []const u8 = "",
    encrypted: bool = false,
    /// The file's index was damaged and had to be rebuilt.
    repaired: bool = false,
    tagged: bool = false,
    bookmarks: usize = 0,
    attachments: usize = 0,
    form_fields: usize = 0,
    /// Signatures present. None of them is verified.
    signatures: usize = 0,
    size: u64 = 0,
};

/// Everything in the result is allocated from `arena` or points into `bytes`.
pub fn read(arena: Allocator, bytes: []const u8, password: []const u8) pdf.document.Error!Info {
    var doc = try pdf.Document.open(arena, bytes, .{ .password = password });
    // Not deinitialised: the strings of the result may live in it, and the
    // arena takes everything.
    const list = try pdf.pages.PageList.build(&doc);
    var out: Info = .{ .size = bytes.len, .pages = list.entries.len };
    out.encrypted = doc.crypt != null;
    out.repaired = doc.repaired;

    // "%PDF-1.7" at the start; a later version may be named in the catalog.
    if (std.mem.indexOf(u8, bytes[0..@min(bytes.len, 1024)], "%PDF-")) |at| {
        const rest = bytes[at + 5 ..];
        var n: usize = 0;
        while (n < @min(rest.len, 8) and isVersionByte(rest[n])) n += 1;
        out.version = rest[0..n];
    }
    if (doc.catalog()) |cat| {
        if (doc.getName(cat, "Version")) |v| {
            // The name may hold any byte: only one shaped like a version counts.
            if (looksLikeVersion(v) and std.mem.order(u8, v, out.version) == .gt) out.version = v;
        }
        if (doc.getDict(cat, "MarkInfo")) |mark| {
            if (doc.get(mark, "Marked")) |m| out.tagged = std.meta.activeTag(m) == .boolean and m.boolean;
        }
    }

    for (0..list.entries.len) |i| {
        const page = pdf.pages.page(&doc, list, i) orelse continue;
        const size = page.displaySize();
        if (out.page_width == 0) {
            out.page_width = size.w;
            out.page_height = size.h;
        } else if (@abs(size.w - out.page_width) > 0.5 or @abs(size.h - out.page_height) > 0.5) {
            out.sizes_vary = true;
            break;
        }
    }

    const docinfo = try pdf.docinfo.read(arena, &doc);
    inline for (.{ "title", "author", "subject", "keywords", "creator", "producer" }) |name| {
        @field(out, name) = @field(docinfo, name);
    }
    out.created = try date(arena, docinfo.created);
    out.modified = try date(arena, docinfo.modified);

    out.bookmarks = countItems(try pdf.outline.read(arena, &doc, list));
    out.attachments = (try pdf.attachments.list(arena, &doc, .{})).len;
    out.form_fields = (try pdf.form.fields(arena, &doc, list)).len;
    out.signatures = (try pdf.signature.list(arena, &doc, list, .{})).len;
    return out;
}

fn countItems(items: []const pdf.outline.Item) usize {
    var n: usize = items.len;
    for (items) |item| n += countItems(item.children);
    return n;
}

/// A PDF date (`D:YYYYMMDDHHmmSSOHH'mm'`, ISO 32000-1 7.9.4) as
/// `YYYY-MM-DD HH:MM:SS+HH:MM`, as far as it goes. Anything else is returned
/// as it is.
pub fn date(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, s, "D:")) return s;
    const rest = s[2..];
    var digits: usize = 0;
    while (digits < @min(rest.len, 14) and std.ascii.isDigit(rest[digits])) digits += 1;
    if (digits < 4 or digits % 2 != 0) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, rest[0..4]);
    const separators = "-- ::";
    var at: usize = 4;
    var k: usize = 0;
    while (at < digits) : ({
        at += 2;
        k += 1;
    }) {
        try out.append(arena, separators[k]);
        try out.appendSlice(arena, rest[at..][0..2]);
    }
    const zone = rest[digits..];
    if (zone.len > 0 and zone[0] == 'Z') {
        try out.append(arena, 'Z');
    } else if (zone.len >= 3 and (zone[0] == '+' or zone[0] == '-') and std.ascii.isDigit(zone[1]) and std.ascii.isDigit(zone[2])) {
        try out.appendSlice(arena, zone[0..3]);
        if (zone.len >= 6 and zone[3] == '\'' and std.ascii.isDigit(zone[4]) and std.ascii.isDigit(zone[5])) {
            try out.append(arena, ':');
            try out.appendSlice(arena, zone[4..6]);
        }
    }
    return out.items;
}

/// Seconds since 1970 of a date as `date` writes it. Null unless it has the
/// time to the second and says which zone that is in.
pub fn epoch(s: []const u8) ?i64 {
    if (s.len < 20 or s[4] != '-' or s[7] != '-' or s[10] != ' ' or s[13] != ':' or s[16] != ':') return null;
    const number = struct {
        fn at(t: []const u8) ?i64 {
            for (t) |c| if (!std.ascii.isDigit(c)) return null;
            return std.fmt.parseInt(i64, t, 10) catch null;
        }
    }.at;
    const year = number(s[0..4]) orelse return null;
    const month = number(s[5..7]) orelse return null;
    const day = number(s[8..10]) orelse return null;
    const hour = number(s[11..13]) orelse return null;
    const minute = number(s[14..16]) orelse return null;
    const second = number(s[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    var offset: i64 = 0;
    const zone = s[19..];
    if (!std.mem.eql(u8, zone, "Z")) {
        if ((zone.len != 3 and zone.len != 6) or (zone[0] != '+' and zone[0] != '-')) return null;
        offset = (number(zone[1..3]) orelse return null) * 3600;
        if (zone.len == 6) offset += (number(zone[4..6]) orelse return null) * 60;
        if (zone[0] == '-') offset = -offset;
    }
    // Days from the civil date, counting years from March.
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const of_era = y - era * 400;
    const of_year = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1;
    const days = era * 146097 + of_era * 365 + @divFloor(of_era, 4) - @divFloor(of_era, 100) + of_year - 719468;
    return days * 86400 + hour * 3600 + minute * 60 + second - offset;
}

/// A name for common page sizes, or null.
pub fn paperName(width: f64, height: f64) ?[]const u8 {
    const sizes = [_]struct { n: []const u8, w: f64, h: f64 }{
        .{ .n = "A3", .w = 842, .h = 1191 },
        .{ .n = "A4", .w = 595, .h = 842 },
        .{ .n = "A5", .w = 420, .h = 595 },
        .{ .n = "letter", .w = 612, .h = 792 },
        .{ .n = "legal", .w = 612, .h = 1008 },
    };
    for (sizes) |s| {
        if (@abs(@min(width, height) - s.w) <= 1.5 and @abs(@max(width, height) - s.h) <= 1.5) return s.n;
    }
    return null;
}

fn isVersionByte(c: u8) bool {
    return std.ascii.isDigit(c) or c == '.';
}

/// Digits and dots, at most 8 bytes: what the header's version may hold.
fn looksLikeVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > 8) return false;
    for (v) |c| if (!isVersionByte(c)) return false;
    return true;
}

/// The block `pinfo` prints for one file.
pub fn writeText(w: *Io.Writer, path: []const u8, i: Info) Io.Writer.Error!void {
    return writeTextWith(w, path, i, null);
}

/// As `writeText`, then every metadata entry when given.
pub fn writeTextWith(w: *Io.Writer, path: []const u8, i: Info, entries: ?[]const meta.Entry) Io.Writer.Error!void {
    try line(w, "file", path);
    try w.writeAll("version:      PDF ");
    try safe.writeSafe(w, i.version);
    try w.print("\npages:        {d}\n", .{i.pages});
    if (i.pages > 0) {
        try w.print("page size:    {d:.0} x {d:.0} pt", .{ i.page_width, i.page_height });
        if (paperName(i.page_width, i.page_height)) |n| try w.print(" ({s}{s})", .{ n, if (i.page_width > i.page_height) ", landscape" else "" });
        try w.writeAll(if (i.sizes_vary) ", other pages differ\n" else "\n");
    }
    try line(w, "title", i.title);
    try line(w, "author", i.author);
    try line(w, "subject", i.subject);
    try line(w, "keywords", i.keywords);
    try line(w, "creator", i.creator);
    try line(w, "producer", i.producer);
    try line(w, "created", i.created);
    try line(w, "modified", i.modified);
    try w.print("encrypted:    {s}\ntagged:       {s}\n", .{ yesNo(i.encrypted), yesNo(i.tagged) });
    if (i.bookmarks > 0) try w.print("bookmarks:    {d}\n", .{i.bookmarks});
    if (i.attachments > 0) try w.print("attachments:  {d}\n", .{i.attachments});
    if (i.form_fields > 0) try w.print("form fields:  {d}\n", .{i.form_fields});
    if (i.signatures > 0) try w.print("signatures:   {d} (not verified)\n", .{i.signatures});
    if (i.repaired) try w.writeAll("damaged:      yes, its index was rebuilt\n");
    try w.print("file size:    {d} bytes\n", .{i.size});
    if (entries) |m| {
        try w.print("metadata:     {d} entries\n", .{m.len});
        try meta.writeText(w, m, "  ");
    }
}

fn yesNo(b: bool) []const u8 {
    return if (b) "yes" else "no";
}

fn line(w: *Io.Writer, label: []const u8, value: []const u8) Io.Writer.Error!void {
    if (value.len == 0) return;
    try w.print("{s}:", .{label});
    try w.splatByteAll(' ', 13 -| label.len);
    try safe.writeSafe(w, value);
    try w.writeByte('\n');
}

/// One JSON object.
pub fn writeJson(w: *Io.Writer, path: []const u8, i: Info) Io.Writer.Error!void {
    return writeJsonWith(w, path, i, null);
}

pub fn writeJsonWith(w: *Io.Writer, path: []const u8, i: Info, entries: ?[]const meta.Entry) Io.Writer.Error!void {
    try w.writeByte('{');
    try pipeline.writePath(w, path);
    try w.writeAll(",\"version\":");
    try core.json.writeString(w, i.version);
    try w.print(",\"pages\":{d},\"page_width\":{d:.2},\"page_height\":{d:.2},\"sizes_vary\":{}", .{ i.pages, i.page_width, i.page_height, i.sizes_vary });
    inline for (.{ "title", "author", "subject", "keywords", "creator", "producer", "created", "modified" }) |name| {
        try w.writeAll(",\"" ++ name ++ "\":");
        const v: []const u8 = @field(i, name);
        if (v.len == 0) try w.writeAll("null") else try core.json.writeString(w, v);
    }
    inline for (.{ "created", "modified" }) |name| {
        if (epoch(@field(i, name))) |seconds|
            try w.print(",\"" ++ name ++ "_epoch\":{d}", .{seconds})
        else
            try w.writeAll(",\"" ++ name ++ "_epoch\":null");
    }
    try w.print(",\"encrypted\":{},\"damaged\":{},\"tagged\":{},\"bookmarks\":{d},\"attachments\":{d},\"form_fields\":{d},\"signatures\":{d},\"size\":{d}", .{ i.encrypted, i.repaired, i.tagged, i.bookmarks, i.attachments, i.form_fields, i.signatures, i.size });
    if (entries) |m| {
        try w.writeAll(",\"metadata\":");
        try meta.writeJson(w, m);
    }
    try w.writeByte('}');
}

test "PDF dates" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("2026-11-27 12:30:05Z", try date(a, "D:20261127123005Z"));
    try t.expectEqualStrings("2026-11-27 12:30:05-05:00", try date(a, "D:20261127123005-05'00'"));
    try t.expectEqualStrings("2026-11", try date(a, "D:202611"));
    try t.expectEqualStrings("yesterday", try date(a, "yesterday"));
    try t.expectEqualStrings("D:xx", try date(a, "D:xx"));
}

test "dates as seconds" {
    const t = std.testing;
    try t.expectEqual(@as(?i64, 0), epoch("1970-01-01 00:00:00Z"));
    try t.expectEqual(@as(?i64, 951868800), epoch("2000-03-01 00:00:00Z"));
    try t.expectEqual(@as(?i64, 18000), epoch("1970-01-01 00:00:00-05:00"));
    try t.expectEqual(@as(?i64, null), epoch("2026-11-27 12:30:05"));
    try t.expectEqual(@as(?i64, null), epoch("2026-11"));
    try t.expectEqual(@as(?i64, null), epoch("yesterday, about noon"));
}

test "paper names ignore orientation" {
    const t = std.testing;
    try t.expectEqualStrings("A4", paperName(842, 595).?);
    try t.expectEqualStrings("letter", paperName(612, 792).?);
    try t.expect(paperName(100, 100) == null);
}

test "a catalog version that is not a version is ignored, and the text is cleaned" {
    const t = std.testing;
    try t.expect(looksLikeVersion("1.7"));
    try t.expect(looksLikeVersion("2"));
    try t.expect(!looksLikeVersion(""));
    try t.expect(!looksLikeVersion("123456789"));
    try t.expect(!looksLikeVersion("9\x1b]0;PWNED\x07"));
    try t.expect(!looksLikeVersion("1.7\u{9b}"));
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeText(&w, "f.pdf", .{ .version = "9\x1b[31m\u{9b}2J" });
    try t.expect(std.mem.indexOf(u8, w.buffered(), "version:      PDF 9?[31m?2J\n") != null);
    try t.expect(std.mem.indexOfScalar(u8, w.buffered(), 0x1b) == null);
}
