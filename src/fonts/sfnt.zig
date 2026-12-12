// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What a TrueType or OpenType font file says about itself (the OpenType
//! specification's name, OS/2, post, head, maxp and cmap tables). Tables are
//! read one by one, so listing many large fonts reads little of each.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ BadFont, ReadFailed, OutOfMemory };

/// Where the bytes come from.
pub const Source = struct {
    context: *const anyopaque,
    /// Fill `buf` from `offset`; false if the file is not that long.
    readAt: *const fn (context: *const anyopaque, offset: u64, buf: []u8) bool,

    /// A font held in memory.
    pub fn memory(data: *const []const u8) Source {
        return .{ .context = @ptrCast(data), .readAt = struct {
            fn read(context: *const anyopaque, offset: u64, buf: []u8) bool {
                const all: *const []const u8 = @ptrCast(@alignCast(context));
                if (offset > all.len or buf.len > all.len - offset) return false;
                @memcpy(buf, all.*[@intCast(offset)..][0..buf.len]);
                return true;
            }
        }.read };
    }

    fn read(s: Source, offset: u64, buf: []u8) Error!void {
        if (!s.readAt(s.context, offset, buf)) return error.BadFont;
    }
};

/// A run of code points the font has glyphs for.
pub const Range = struct { first: u21, last: u21 };

pub const Face = struct {
    family: []const u8 = "",
    style: []const u8 = "",
    full_name: []const u8 = "",
    postscript_name: []const u8 = "",
    version: []const u8 = "",
    copyright: []const u8 = "",
    license: []const u8 = "",
    /// Outlines are CFF (PostScript) rather than TrueType.
    cff: bool = false,
    glyphs: u16 = 0,
    units_per_em: u16 = 0,
    /// 100 (thin) to 900 (black); 0 if not said.
    weight: u16 = 0,
    italic: bool = false,
    monospace: bool = false,
    coverage: []const Range = &.{},

    pub fn covered(f: Face) usize {
        var n: usize = 0;
        for (f.coverage) |r| n += @as(usize, r.last - r.first) + 1;
        return n;
    }

    pub fn has(f: Face, code: u21) bool {
        for (f.coverage) |r| if (code >= r.first and code <= r.last) return true;
        return false;
    }
};

fn u16At(d: []const u8, off: usize) Error!u16 {
    if (off + 2 > d.len) return error.BadFont;
    return std.mem.readInt(u16, d[off..][0..2], .big);
}

fn u32At(d: []const u8, off: usize) Error!u32 {
    if (off + 4 > d.len) return error.BadFont;
    return std.mem.readInt(u32, d[off..][0..4], .big);
}

const max_faces = 64;
const max_table = 4 << 20;

/// Offsets of the fonts in a file: one, or the members of a collection.
pub fn faceOffsets(s: Source, out: *[max_faces]u32) Error![]const u32 {
    var head: [12]u8 = undefined;
    try s.read(0, &head);
    if (!std.mem.eql(u8, head[0..4], "ttcf")) {
        out[0] = 0;
        return out[0..1];
    }
    const n = @min(try u32At(&head, 8), max_faces);
    for (0..n) |i| {
        var four: [4]u8 = undefined;
        try s.read(12 + 4 * i, &four);
        out[i] = std.mem.readInt(u32, &four, .big);
    }
    if (n == 0) return error.BadFont;
    return out[0..n];
}

const Tables = struct {
    cff: bool = false,
    name: ?[2]u32 = null,
    os2: ?[2]u32 = null,
    post: ?[2]u32 = null,
    head: ?[2]u32 = null,
    maxp: ?[2]u32 = null,
    cmap: ?[2]u32 = null,
};

fn directory(s: Source, base: u32) Error!Tables {
    var head: [12]u8 = undefined;
    try s.read(base, &head);
    const tag = try u32At(&head, 0);
    if (tag != 0x00010000 and tag != 0x74727565 and tag != 0x4F54544F) return error.BadFont;
    var t: Tables = .{};
    const n = @min(try u16At(&head, 4), 256);
    for (0..n) |i| {
        var rec: [16]u8 = undefined;
        try s.read(@as(u64, base) + 12 + 16 * i, &rec);
        const where = [2]u32{ try u32At(&rec, 8), try u32At(&rec, 12) };
        const name = rec[0..4];
        if (std.mem.eql(u8, name, "name")) t.name = where;
        if (std.mem.eql(u8, name, "OS/2")) t.os2 = where;
        if (std.mem.eql(u8, name, "post")) t.post = where;
        if (std.mem.eql(u8, name, "head")) t.head = where;
        if (std.mem.eql(u8, name, "maxp")) t.maxp = where;
        if (std.mem.eql(u8, name, "cmap")) t.cmap = where;
        if (std.mem.eql(u8, name, "CFF ") or std.mem.eql(u8, name, "CFF2")) t.cff = true;
    }
    return t;
}

fn table(gpa: Allocator, s: Source, where: ?[2]u32, limit: u32) Error!?[]u8 {
    const w = where orelse return null;
    const len = @min(w[1], limit);
    const data = try gpa.alloc(u8, len);
    errdefer gpa.free(data);
    try s.read(w[0], data);
    return data;
}

pub const Wanted = struct { coverage: bool = true };

/// Read the font at `base`. Everything returned is allocated in `arena`.
pub fn read(arena: Allocator, s: Source, base: u32, wanted: Wanted) Error!Face {
    const t = try directory(s, base);
    // The tables are read to be parsed and dropped: a collection of faces that
    // share big tables must not keep a copy of them for each.
    var temporary: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    var f: Face = .{ .cff = t.cff };
    if (try table(scratch, s, t.name, max_table)) |d| try readNames(arena, d, &f);
    _ = temporary.reset(.retain_capacity);
    if (try table(scratch, s, t.head, 54)) |d| {
        f.units_per_em = try u16At(d, 18);
        f.italic = (try u16At(d, 44)) & 2 != 0;
    }
    if (try table(scratch, s, t.maxp, 6)) |d| f.glyphs = try u16At(d, 4);
    if (try table(scratch, s, t.os2, 78)) |d| {
        if (d.len >= 6) f.weight = try u16At(d, 4);
        // PANOSE proportion 9: monospaced.
        if (d.len >= 36 and d[32] == 2 and d[35] == 9) f.monospace = true;
    }
    if (try table(scratch, s, t.post, 16)) |d| {
        if (d.len >= 16 and (try u32At(d, 12)) != 0) f.monospace = true;
    }
    if (wanted.coverage) {
        _ = temporary.reset(.retain_capacity);
        if (try table(scratch, s, t.cmap, max_table)) |d| f.coverage = try readCoverage(arena, d);
    }
    return f;
}

/// The name table: Windows or Unicode names in UTF-16, else Macintosh.
fn readNames(arena: Allocator, d: []const u8, f: *Face) Error!void {
    const count = try u16At(d, 2);
    const strings = try u16At(d, 4);
    var best: [32]u8 = @splat(0);
    var values: [32][]const u8 = @splat("");
    for (0..count) |i| {
        const rec = 6 + 12 * i;
        const platform = try u16At(d, rec);
        const language = try u16At(d, rec + 4);
        const id = try u16At(d, rec + 6);
        if (id >= values.len) continue;
        // English wins, then any Unicode name, then Macintosh.
        const rank: u8 = switch (platform) {
            3 => if (language == 0x409) 4 else 2,
            0 => 3,
            1 => if (language == 0) 1 else 0,
            else => 0,
        };
        if (rank <= best[id]) continue;
        const len = try u16At(d, rec + 8);
        const off = @as(usize, strings) + try u16At(d, rec + 10);
        if (off + len > d.len) continue;
        values[id] = try decodeName(arena, d[off..][0..len], platform != 1);
        best[id] = rank;
    }
    // 16 and 17 are the family and style when 1 and 2 are cut down for old
    // programs.
    f.family = if (values[16].len > 0) values[16] else values[1];
    f.style = if (values[17].len > 0) values[17] else values[2];
    f.full_name = values[4];
    f.version = values[5];
    f.postscript_name = values[6];
    f.copyright = values[0];
    f.license = values[13];
}

/// A name as UTF-8 without control characters.
fn decodeName(arena: Allocator, bytes: []const u8, wide: bool) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len and out.items.len < 2000) {
        var code: u21 = undefined;
        if (wide) {
            if (i + 2 > bytes.len) break;
            var unit: u21 = std.mem.readInt(u16, bytes[i..][0..2], .big);
            i += 2;
            if (unit >= 0xD800 and unit < 0xDC00 and i + 2 <= bytes.len) {
                const low = std.mem.readInt(u16, bytes[i..][0..2], .big);
                if (low >= 0xDC00 and low < 0xE000) {
                    unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
                    i += 2;
                }
            }
            code = unit;
        } else {
            // Mac Roman: only its ASCII half is taken.
            code = if (bytes[i] < 0x80) bytes[i] else '?';
            i += 1;
        }
        if (code == '\n' or code == '\t' or code == '\r') code = ' ';
        const control = code < 0x20 or (code >= 0x7f and code < 0xa0) or (code >= 0x202A and code <= 0x202E) or (code >= 0x2066 and code <= 0x2069);
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(if (control) '?' else code, &buf) catch blk: {
            buf[0] = '?';
            break :blk 1;
        };
        try out.appendSlice(arena, buf[0..n]);
    }
    return std.mem.trim(u8, out.items, " ");
}

/// The code points the best cmap subtable maps to a glyph, as runs.
fn readCoverage(arena: Allocator, d: []const u8) Error![]const Range {
    const n = try u16At(d, 2);
    var four: ?usize = null;
    var twelve: ?usize = null;
    for (0..n) |i| {
        const platform = try u16At(d, 4 + 8 * i);
        const encoding = try u16At(d, 6 + 8 * i);
        const off = try u32At(d, 8 + 8 * i);
        const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
        if (!unicode or off + 2 > d.len) continue;
        switch (try u16At(d, off)) {
            4 => four = off,
            12 => twelve = off,
            else => {},
        }
    }
    var out: std.ArrayList(Range) = .empty;
    if (twelve) |sub| {
        const groups = @min(try u32At(d, sub + 12), 100_000);
        for (0..groups) |g| {
            const first = try u32At(d, sub + 16 + 12 * g);
            const last = try u32At(d, sub + 20 + 12 * g);
            if (first > last or last > 0x10FFFF) continue;
            try add(arena, &out, @intCast(first), @intCast(last));
        }
    } else if (four) |sub| {
        const seg2 = try u16At(d, sub + 6);
        const ends = sub + 14;
        const starts = ends + seg2 + 2;
        const ranges = starts + 2 * @as(usize, seg2);
        for (0..seg2 / 2) |s| {
            const first = try u16At(d, starts + 2 * s);
            const last = try u16At(d, ends + 2 * s);
            if (first > last or first == 0xFFFF) continue;
            const offset = try u16At(d, ranges + 2 * s);
            if (offset == 0) {
                try add(arena, &out, first, last);
                continue;
            }
            // A glyph array, in which 0 marks a character not there.
            var code: u32 = first;
            while (code <= last) : (code += 1) {
                const at = ranges + 2 * s + offset + 2 * (code - first);
                if (at + 2 > d.len) break;
                if ((try u16At(d, at)) != 0) try add(arena, &out, @intCast(code), @intCast(code));
            }
        }
    }
    return out.items;
}

/// Append a run, joining it to the last when they meet.
fn add(arena: Allocator, out: *std.ArrayList(Range), first: u21, last: u21) Error!void {
    if (out.items.len > 0) {
        const prev = &out.items[out.items.len - 1];
        // Overlapping or unsorted runs in a damaged font are dropped.
        if (first <= prev.last) return;
        if (first == prev.last + 1) {
            prev.last = last;
            return;
        }
    }
    try out.append(arena, .{ .first = first, .last = last });
}

test "names are decoded and cannot act on a terminal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("A?é", try decodeName(arena.allocator(), "\x00A\x00\x1b\x00\xe9", true));
    try std.testing.expectEqualStrings("\u{1F600}", try decodeName(arena.allocator(), "\xd8\x3d\xde\x00", true));
    try std.testing.expectEqualStrings("x??", try decodeName(arena.allocator(), "x\x07\x90", false));
}

test "runs are joined" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(Range) = .empty;
    try add(arena.allocator(), &out, 32, 40);
    try add(arena.allocator(), &out, 41, 50);
    try add(arena.allocator(), &out, 45, 46);
    try add(arena.allocator(), &out, 60, 60);
    const face: Face = .{ .coverage = out.items };
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqual(@as(usize, 20), face.covered());
    try std.testing.expect(face.has(50) and !face.has(55));
}

test "not a font" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text: []const u8 = "this is not a font at all";
    try std.testing.expectError(error.BadFont, read(arena.allocator(), .memory(&text), 0, .{}));
    const short: []const u8 = "ab";
    var offsets: [max_faces]u32 = undefined;
    try std.testing.expectError(error.BadFont, faceOffsets(.memory(&short), &offsets));
}
