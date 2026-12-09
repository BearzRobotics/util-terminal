// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! All the metadata of an image file as `media/meta.zig` entries: every EXIF
//! tag (named or not), XMP properties, IPTC datasets, PNG text chunks and
//! modification time, JPEG and GIF comments, and the colour profile name.
//!
//! Where each kind lives: JPEG APP1 (Exif or XMP), APP13 (Photoshop IRB with
//! IPTC-NAA), COM; PNG tEXt, iTXt, tIME, eXIf; GIF comment extensions; WebP
//! EXIF and XMP chunks. Compressed PNG text (zTXt, compressed iTXt) is not
//! read. The data is untrusted and every length is checked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Format = @import("format.zig").Format;
const exif = @import("exif.zig");
const meta = @import("../meta.zig");
const info_mod = @import("info.zig");

const xmp_id = "http://ns.adobe.com/xap/1.0/\x00";

/// The metadata of `data`, which is a file of `info.format` (or the first
/// part of one). Strings belong to `arena`.
pub fn collect(arena: Allocator, data: []const u8, info: info_mod.Info) Allocator.Error![]const meta.Entry {
    var l = meta.List.init(arena);
    switch (info.format) {
        .jpeg => try jpeg(&l, data),
        .png => try png(&l, data),
        .gif => try gif(&l, data),
        .webp => try webp(&l, data),
        else => {},
    }
    if (info.icc()) |name| try l.add("icc", "Profile", name);
    return l.items.items;
}

fn be16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}
fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}
fn le32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// ISO 8859-1 as UTF-8.
fn latin1(arena: Allocator, b: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (b) |c| {
        if (c < 0x80) {
            try out.append(arena, c);
        } else {
            try out.append(arena, 0xC0 | (c >> 6));
            try out.append(arena, 0x80 | (c & 0x3F));
        }
    }
    return out.items;
}

// ---- PNG ----

fn png(l: *meta.List, b: []const u8) Allocator.Error!void {
    var i: usize = 8;
    while (i + 12 <= b.len and !l.full()) {
        const len = be32(b, i);
        const kind = b[i + 4 .. i + 8];
        const start = i + 8;
        if (len > b.len - start) return;
        const body = b[start .. start + len];
        if (std.mem.eql(u8, kind, "tEXt")) {
            if (std.mem.indexOfScalar(u8, body, 0)) |nul| {
                try l.add("png", try latin1(l.arena, body[0..nul]), try latin1(l.arena, body[nul + 1 ..]));
            }
        } else if (std.mem.eql(u8, kind, "iTXt")) {
            try itxt(l, body);
        } else if (std.mem.eql(u8, kind, "tIME") and body.len == 7) {
            try l.addFmt("png", "Time", "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ be16(body, 0), body[2], body[3], body[4], body[5], body[6] });
        } else if (std.mem.eql(u8, kind, "eXIf")) {
            try exif.addAll(l, body);
        } else if (std.mem.eql(u8, kind, "IEND")) return;
        i = start + len + 4;
    }
}

fn itxt(l: *meta.List, body: []const u8) Allocator.Error!void {
    const nul = std.mem.indexOfScalar(u8, body, 0) orelse return;
    if (body.len < nul + 3) return;
    const keyword = body[0..nul];
    const compressed = body[nul + 1] != 0;
    var rest = body[nul + 3 ..];
    // language tag, then translated keyword, each ending in NUL
    const n1 = std.mem.indexOfScalar(u8, rest, 0) orelse return;
    rest = rest[n1 + 1 ..];
    const n2 = std.mem.indexOfScalar(u8, rest, 0) orelse return;
    const text = rest[n2 + 1 ..];
    if (compressed) return;
    if (std.mem.eql(u8, keyword, "XML:com.adobe.xmp")) {
        try meta.addXmp(l, text);
    } else {
        try l.add("png", try latin1(l.arena, keyword), text);
    }
}

// ---- JPEG ----

fn jpeg(l: *meta.List, b: []const u8) Allocator.Error!void {
    var i: usize = 2;
    while (i + 4 <= b.len and !l.full()) {
        if (b[i] != 0xFF) return;
        const marker = b[i + 1];
        if (marker == 0xFF) {
            i += 1;
            continue;
        }
        if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            i += 2;
            continue;
        }
        if (marker == 0xDA or marker == 0xD9) return;
        const seg = be16(b, i + 2);
        if (seg < 2) return;
        const end = i + 2 + @as(usize, seg);
        if (end > b.len) return;
        const body = b[i + 4 .. end];
        switch (marker) {
            0xFE => try l.add("jpeg", "Comment", body),
            0xE1 => {
                if (body.len > 6 and std.mem.eql(u8, body[0..6], "Exif\x00\x00")) {
                    try exif.addAll(l, body[6..]);
                } else if (body.len > xmp_id.len and std.mem.eql(u8, body[0..xmp_id.len], xmp_id)) {
                    try meta.addXmp(l, body[xmp_id.len..]);
                }
            },
            0xED => try photoshop(l, body),
            else => {},
        }
        i = end;
    }
}

/// Photoshop image resources; the IPTC-NAA record is resource 0x0404.
fn photoshop(l: *meta.List, b: []const u8) Allocator.Error!void {
    const id = "Photoshop 3.0\x00";
    if (b.len < id.len or !std.mem.eql(u8, b[0..id.len], id)) return;
    var i: usize = id.len;
    while (i + 12 <= b.len) {
        if (!std.mem.eql(u8, b[i .. i + 4], "8BIM")) return;
        const res = be16(b, i + 4);
        // Pascal-string name, padded to even length in total.
        var at = i + 6;
        const nlen = b[at];
        at += 1 + nlen;
        if (at % 2 != 0) at += 1;
        if (at + 4 > b.len) return;
        const size = be32(b, at);
        at += 4;
        if (size > b.len - at) return;
        if (res == 0x0404) try iptc(l, b[at .. at + size]);
        i = at + size + (size & 1);
    }
}

fn iptcName(record: u8, dataset: u8) ?[]const u8 {
    if (record != 2) return null;
    return switch (dataset) {
        5 => "ObjectName",
        7 => "EditStatus",
        10 => "Urgency",
        15 => "Category",
        20 => "SupplementalCategory",
        25 => "Keywords",
        40 => "SpecialInstructions",
        55 => "DateCreated",
        60 => "TimeCreated",
        62 => "DigitalCreationDate",
        63 => "DigitalCreationTime",
        65 => "OriginatingProgram",
        80 => "By-line",
        85 => "By-lineTitle",
        90 => "City",
        92 => "Sublocation",
        95 => "Province-State",
        100 => "CountryCode",
        101 => "Country",
        103 => "OriginalTransmissionReference",
        105 => "Headline",
        110 => "Credit",
        115 => "Source",
        116 => "CopyrightNotice",
        120 => "Caption-Abstract",
        122 => "Writer-Editor",
        else => null,
    };
}

fn iptc(l: *meta.List, b: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i + 5 <= b.len and !l.full()) {
        if (b[i] != 0x1C) return;
        const record = b[i + 1];
        const dataset = b[i + 2];
        const len = be16(b, i + 3);
        if (len & 0x8000 != 0) return; // extended length: not used by text datasets
        i += 5;
        if (len > b.len - i) return;
        const value = b[i .. i + len];
        i += len;
        if (record != 2) continue;
        var buf: [24]u8 = undefined;
        const name = iptcName(record, dataset) orelse (std.fmt.bufPrint(&buf, "Dataset {d}:{d}", .{ record, dataset }) catch continue);
        // Text datasets only: the rest (such as the version number) is binary.
        if (dataset == 0) continue;
        try l.add("iptc", name, value);
    }
}

// ---- GIF ----

fn gif(l: *meta.List, b: []const u8) Allocator.Error!void {
    if (b.len < 13) return;
    var i: usize = 13;
    if (b[10] & 0x80 != 0) i += 3 * (@as(usize, 1) << @intCast((b[10] & 7) + 1));
    var blocks: usize = 0;
    while (i < b.len and blocks < 100000 and !l.full()) : (blocks += 1) {
        switch (b[i]) {
            0x3B => return,
            0x21 => {
                if (i + 2 > b.len) return;
                const label = b[i + 1];
                i += 2;
                var comment: std.ArrayList(u8) = .empty;
                while (i < b.len and b[i] != 0) {
                    const n: usize = b[i];
                    if (i + 1 + n > b.len) return;
                    if (label == 0xFE and comment.items.len < meta.max_value) try comment.appendSlice(l.arena, b[i + 1 ..][0..n]);
                    i += 1 + n;
                }
                i += 1;
                if (label == 0xFE) try l.add("gif", "Comment", comment.items);
            },
            0x2C => {
                if (i + 10 > b.len) return;
                const flags = b[i + 9];
                i += 10;
                if (flags & 0x80 != 0) i += 3 * (@as(usize, 1) << @intCast((flags & 7) + 1));
                i += 1; // LZW minimum code size
                while (i < b.len and b[i] != 0) i += 1 + @as(usize, b[i]);
                i += 1;
            },
            else => return,
        }
    }
}

// ---- WebP ----

fn webp(l: *meta.List, b: []const u8) Allocator.Error!void {
    var i: usize = 12;
    while (i + 8 <= b.len and !l.full()) {
        const kind = b[i .. i + 4];
        const size = le32(b, i + 4);
        const start = i + 8;
        if (size > b.len - start) return;
        const body = b[start .. start + size];
        if (std.mem.eql(u8, kind, "EXIF")) {
            const tiff = if (body.len > 6 and std.mem.eql(u8, body[0..6], "Exif\x00\x00")) body[6..] else body;
            try exif.addAll(l, tiff);
        } else if (std.mem.eql(u8, kind, "XMP ")) {
            try meta.addXmp(l, body);
        }
        i = start + size + (size & 1);
    }
}

// ---- tests ----

fn pngChunk(out: *std.ArrayList(u8), a: Allocator, kind: *const [4]u8, body: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(body.len), .big);
    try out.appendSlice(a, &len);
    try out.appendSlice(a, kind);
    try out.appendSlice(a, body);
    try out.appendSlice(a, &.{ 0, 0, 0, 0 }); // CRC, not checked
}

test "PNG text chunks, XMP and time" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: std.ArrayList(u8) = .empty;
    try f.appendSlice(a, "\x89PNG\r\n\x1a\n");
    try pngChunk(&f, a, "tEXt", "Author\x00Ada \xe9");
    try pngChunk(&f, a, "tEXt", "Custom Key\x00my value");
    try pngChunk(&f, a, "iTXt", "XML:com.adobe.xmp\x00\x00\x00\x00\x00<x:xmpmeta><rdf:Description xmp:Label=\"Blue\"/></x:xmpmeta>");
    try pngChunk(&f, a, "iTXt", "Title\x00\x00\x00en\x00Titel\x00Sunset");
    try pngChunk(&f, a, "tIME", &.{ 0x07, 0xEA, 12, 9, 5, 4, 3 });
    try pngChunk(&f, a, "IEND", "");
    const got = try collect(a, f.items, .{ .format = .png, .width = 1, .height = 1 });
    try t.expectEqual(@as(usize, 5), got.len);
    try t.expectEqualStrings("Author", got[0].key);
    try t.expectEqualStrings("Ada \u{e9}", got[0].value);
    try t.expectEqualStrings("Custom Key", got[1].key);
    try t.expectEqualStrings("xmp:Label", got[2].key);
    try t.expectEqualStrings("Sunset", got[3].value);
    try t.expectEqualStrings("2026-12-09 05:04:03", got[4].value);
    try t.expect(meta.matchesAll(got, &.{meta.parseQuery("custom key=VALUE").?}));
}

test "JPEG comment, XMP and IPTC" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: std.ArrayList(u8) = .empty;
    try f.appendSlice(a, &.{ 0xFF, 0xD8 });
    const com = "made by hand";
    try f.appendSlice(a, &.{ 0xFF, 0xFE, 0, com.len + 2 });
    try f.appendSlice(a, com);
    const xmp = xmp_id ++ "<x:xmpmeta><rdf:Description dc:creator=\"Ada\"/></x:xmpmeta>";
    try f.appendSlice(a, &.{ 0xFF, 0xE1, 0, xmp.len + 2 });
    try f.appendSlice(a, xmp);
    // Photoshop block: one 8BIM 0x0404 resource with a City and a Keywords dataset.
    var ps: std.ArrayList(u8) = .empty;
    try ps.appendSlice(a, "Photoshop 3.0\x00" ++ "8BIM\x04\x04\x00\x00");
    var ds: std.ArrayList(u8) = .empty;
    try ds.appendSlice(a, &.{ 0x1c, 2, 90, 0, 4 });
    try ds.appendSlice(a, "Oslo");
    try ds.appendSlice(a, &.{ 0x1c, 2, 25, 0, 3 });
    try ds.appendSlice(a, "red");
    try ps.appendSlice(a, &.{ 0, 0, 0, @intCast(ds.items.len) });
    try ps.appendSlice(a, ds.items);
    if (ds.items.len % 2 != 0) try ps.append(a, 0);
    try f.appendSlice(a, &.{ 0xFF, 0xED, @intCast((ps.items.len + 2) >> 8), @intCast((ps.items.len + 2) & 0xFF) });
    try f.appendSlice(a, ps.items);
    try f.appendSlice(a, &.{ 0xFF, 0xDA, 0, 2 });
    const got = try collect(a, f.items, .{ .format = .jpeg, .width = 1, .height = 1 });
    try t.expectEqual(@as(usize, 4), got.len);
    try t.expectEqualStrings("made by hand", got[0].value);
    try t.expectEqualStrings("dc:creator", got[1].key);
    try t.expectEqualStrings("City", got[2].key);
    try t.expectEqualStrings("Oslo", got[2].value);
    try t.expectEqualStrings("Keywords", got[3].key);
}

test "GIF comment" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gif_bytes = "GIF89a" ++ "\x01\x00\x01\x00\x00\x00\x00" ++ "\x21\xfe\x05hello\x00" ++ "\x3b";
    const got = try collect(a, gif_bytes, .{ .format = .gif, .width = 1, .height = 1 });
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expectEqualStrings("Comment", got[0].key);
    try t.expectEqualStrings("hello", got[0].value);
}

test "EXIF: every tag, named or not" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // II, 42, IFD0 at 8: Make "Canon\0" (offset 38), tag 0x9999 SHORT 7, Artist (offset 44).
    var b: [60]u8 = @splat(0);
    @memcpy(b[0..8], "II\x2a\x00\x08\x00\x00\x00");
    std.mem.writeInt(u16, b[8..10], 3, .little);
    const put = struct {
        fn entry(buf: []u8, at: usize, tag: u16, typ: u16, count: u32, value: u32) void {
            std.mem.writeInt(u16, buf[at..][0..2], tag, .little);
            std.mem.writeInt(u16, buf[at + 2 ..][0..2], typ, .little);
            std.mem.writeInt(u32, buf[at + 4 ..][0..4], count, .little);
            std.mem.writeInt(u32, buf[at + 8 ..][0..4], value, .little);
        }
    }.entry;
    put(&b, 10, 0x010F, 2, 6, 50);
    put(&b, 22, 0x013B, 2, 4, 0x00414441); // "ADA\0" inline
    put(&b, 34, 0x9999, 3, 1, 7);
    @memcpy(b[50..56], "Canon\x00");
    var l = meta.List.init(a);
    try exif.addAll(&l, &b);
    const got = l.items.items;
    try t.expectEqual(@as(usize, 3), got.len);
    try t.expectEqualStrings("Make", got[0].key);
    try t.expectEqualStrings("Canon", got[0].value);
    try t.expectEqualStrings("Artist", got[1].key);
    try t.expectEqualStrings("Tag 0x9999", got[2].key);
    try t.expectEqualStrings("7", got[2].value);
}
