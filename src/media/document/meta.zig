// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Every piece of metadata a PDF or EPUB holds, as (group, key, value)
//! entries: all keys of a PDF's Info dictionary (custom ones too), its XMP
//! packet, and the fields of an EPUB's package metadata. Everything is a
//! claim the file makes. Call it inside `isolate.run`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const meta = @import("../meta.zig");
const book = @import("book.zig");

pub fn collect(arena: Allocator, bytes: []const u8, password: []const u8) ![]const meta.Entry {
    if (book.looksLike(bytes)) return epub(arena, bytes);
    return pdfEntries(arena, bytes, password);
}

fn pdfEntries(arena: Allocator, bytes: []const u8, password: []const u8) ![]const meta.Entry {
    var l = meta.List.init(arena);
    var doc = try pdf.Document.open(arena, bytes, .{ .password = password });
    if (doc.getDict(doc.trailer, "Info")) |dict| {
        var left: usize = pdf.write.max_listed_bytes;
        for (dict.entries) |e| {
            if (l.full()) break;
            switch (doc.resolve(e.value)) {
                .string => |s| try l.add("info", e.key, try pdf.write.listedText(arena, s, &left)),
                .name => |n| try l.add("info", e.key, n),
                .integer => |n| try l.addFmt("info", e.key, "{d}", .{n}),
                .real => |n| try l.addFmt("info", e.key, "{d}", .{n}),
                .boolean => |n| try l.add("info", e.key, if (n) "true" else "false"),
                else => {},
            }
        }
    }
    if (doc.catalog()) |cat| {
        if (doc.get(cat, "Metadata")) |m| switch (m) {
            .stream => |st| {
                const data = doc.streamData(st) catch &[_]u8{};
                if (data.len <= 4 << 20) try meta.addXmp(&l, data);
            },
            else => {},
        };
    }
    return l.items.items;
}

fn epub(arena: Allocator, bytes: []const u8) ![]const meta.Entry {
    var l = meta.List.init(arena);
    const b = try book.Book.open(arena, bytes);
    const m = b.publication.metadata;
    for (m.titles) |t| try l.add("epub", "title", t);
    for (m.contributors) |c| try l.add("epub", if (c.creator) "creator" else "contributor", c.name);
    for (m.languages) |t| try l.add("epub", "language", t);
    for (m.subjects) |t| try l.add("epub", "subject", t);
    try l.add("epub", "identifier", m.identifier);
    try l.add("epub", "publisher", m.publisher);
    try l.add("epub", "date", m.date);
    try l.add("epub", "description", m.description);
    try l.add("epub", "rights", m.rights);
    return l.items.items;
}

test "Info keys: standard and custom, and XMP" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R /Metadata 4 0 R >>\nendobj\n" ++
        "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n" ++
        "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] >>\nendobj\n" ++
        "4 0 obj\n<< /Type /Metadata /Subtype /XML /Length 76 >>\nstream\n" ++
        "<x:xmpmeta><rdf:Description xmlns:dc=\"d\" dc:creator=\"Alice\"/></x:xmpmeta>\nendstream\nendobj\n" ++
        "5 0 obj\n<< /Title (Hello) /Project (Falcon) /Revision 7 >>\nendobj\n" ++
        "trailer\n<< /Root 1 0 R /Info 5 0 R /Size 6 >>\n%%EOF\n";
    const e = try collect(a, text, "");
    const expectKey = struct {
        fn f(entries: []const meta.Entry, key: []const u8, value: []const u8) !void {
            for (entries) |x| if (std.mem.eql(u8, x.key, key) and std.mem.eql(u8, x.value, value)) return;
            return error.Missing;
        }
    }.f;
    try expectKey(e, "Title", "Hello");
    try expectKey(e, "Project", "Falcon");
    try expectKey(e, "Revision", "7");
    // The XMP stream's value comes under its own group.
    var found = false;
    for (e) |x| if (std.mem.eql(u8, x.group, "xmp") and std.mem.eql(u8, x.key, "dc:creator") and std.mem.eql(u8, x.value, "Alice")) {
        found = true;
    };
    try std.testing.expect(found);
}
