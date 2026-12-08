// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Unicode character names, categories and blocks, from the table made by
//! third_party/unicode/generate.py and built into the program compressed.

const std = @import("std");

const packed_table = @embedFile("unicode_names");

pub const Char = struct {
    code: u21,
    /// General category ("Lu", "Cc"; "Cn" for unassigned).
    category: []const u8,
    /// Empty when the character has no name.
    name: []const u8,
    /// Other names, separated by ';'.
    aliases: []const u8 = "",

    /// Whether the character may be written to a terminal as itself. Controls,
    /// format characters (which include the direction overrides), line and
    /// paragraph separators, surrogates and unassigned code points may not.
    pub fn printable(c: Char) bool {
        const g = c.category;
        if (std.mem.eql(u8, g, "Zl") or std.mem.eql(u8, g, "Zp")) return false;
        if (g[0] != 'C') return true;
        return std.mem.eql(u8, g, "Co");
    }

    /// A mark that combines with the character before it.
    pub fn combining(c: Char) bool {
        return std.mem.eql(u8, c.category, "Mn") or std.mem.eql(u8, c.category, "Me");
    }
};

pub const Block = struct { first: u21, last: u21, name: []const u8 };

const Range = struct { first: u21, last: u21, category: []const u8, prefix: []const u8 };

pub const Table = struct {
    arena: std.heap.ArenaAllocator,
    blocks: []const Block,
    ranges: []const Range,
    /// Listed characters, in code point order.
    chars: []const Char,

    pub fn load(gpa: std.mem.Allocator) !Table {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var input: std.Io.Reader = .fixed(packed_table);
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        var inflate = std.compress.flate.Decompress.init(&input, .gzip, window);
        const text = try inflate.reader.allocRemaining(a, .limited(8 << 20));

        var blocks: std.ArrayList(Block) = .empty;
        var ranges: std.ArrayList(Range) = .empty;
        var chars: std.ArrayList(Char) = .empty;
        try chars.ensureTotalCapacity(a, 41000);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, '\t');
            const kind = f.first();
            const one = f.next() orelse return error.BadTable;
            const first = try std.fmt.parseInt(u21, one, 16);
            if (std.mem.eql(u8, kind, "C")) {
                try chars.append(a, .{
                    .code = first,
                    .category = f.next() orelse return error.BadTable,
                    .name = f.next() orelse return error.BadTable,
                    .aliases = f.next() orelse "",
                });
                continue;
            }
            const last = try std.fmt.parseInt(u21, f.next() orelse return error.BadTable, 16);
            if (std.mem.eql(u8, kind, "B")) {
                try blocks.append(a, .{ .first = first, .last = last, .name = f.next() orelse return error.BadTable });
            } else {
                try ranges.append(a, .{
                    .first = first,
                    .last = last,
                    .category = f.next() orelse return error.BadTable,
                    .prefix = f.next() orelse "",
                });
            }
        }
        return .{ .arena = arena, .blocks = blocks.items, .ranges = ranges.items, .chars = chars.items };
    }

    pub fn deinit(t: *Table) void {
        t.arena.deinit();
    }

    /// The character at `code`. `name_buf` holds names made from the code
    /// point (ideographs, Hangul syllables) and must outlive the result.
    pub fn get(t: *const Table, code: u21, name_buf: *[64]u8) Char {
        const i = std.sort.lowerBound(Char, t.chars, code, compare);
        if (i < t.chars.len and t.chars[i].code == code) return t.chars[i];
        for (t.ranges) |r| {
            if (code < r.first or code > r.last) continue;
            const name = if (std.mem.eql(u8, r.prefix, "HANGUL"))
                hangulName(code, name_buf)
            else if (r.prefix.len > 0)
                std.fmt.bufPrint(name_buf, "{s}{X:0>4}", .{ r.prefix, code }) catch ""
            else
                "";
            return .{ .code = code, .category = r.category, .name = name };
        }
        return .{ .code = code, .category = "Cn", .name = "" };
    }

    pub fn blockOf(t: *const Table, code: u21) ?Block {
        for (t.blocks) |b| if (code >= b.first and code <= b.last) return b;
        return null;
    }

    fn compare(code: u21, c: Char) std.math.Order {
        return std.math.order(code, c.code);
    }
};

fn hangulName(code: u21, buf: *[64]u8) []const u8 {
    const leads = [_][]const u8{ "G", "GG", "N", "D", "DD", "R", "M", "B", "BB", "S", "SS", "", "J", "JJ", "C", "K", "T", "P", "H" };
    const vowels = [_][]const u8{ "A", "AE", "YA", "YAE", "EO", "E", "YEO", "YE", "O", "WA", "WAE", "OE", "YO", "U", "WEO", "WE", "WI", "YU", "EU", "YI", "I" };
    const tails = [_][]const u8{ "", "G", "GG", "GS", "N", "NJ", "NH", "D", "L", "LG", "LM", "LB", "LS", "LT", "LP", "LH", "M", "B", "BS", "S", "SS", "NG", "J", "C", "K", "T", "P", "H" };
    const n = code - 0xAC00;
    return std.fmt.bufPrint(buf, "HANGUL SYLLABLE {s}{s}{s}", .{
        leads[n / (vowels.len * tails.len)],
        vowels[n % (vowels.len * tails.len) / tails.len],
        tails[n % tails.len],
    }) catch "";
}

/// Whether every word of `query` begins a word of the name or of an alias.
/// Case is ignored; words are separated by spaces and hyphens.
pub fn matches(c: Char, query: []const []const u8) bool {
    for (query) |q| {
        var it = std.mem.tokenizeAny(u8, q, " -");
        while (it.next()) |word| {
            if (!beginsWord(c.name, word) and !beginsWord(c.aliases, word)) return false;
        }
    }
    return true;
}

fn beginsWord(text: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " -;");
    while (it.next()) |w| if (std.ascii.startsWithIgnoreCase(w, word)) return true;
    return false;
}

test "names, categories and blocks" {
    var t = try Table.load(std.testing.allocator);
    defer t.deinit();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("LATIN CAPITAL LETTER A", t.get('A', &buf).name);
    try std.testing.expectEqualStrings("Lu", t.get('A', &buf).category);
    try std.testing.expectEqualStrings("NULL", t.get(0, &buf).name);
    try std.testing.expectEqualStrings("CJK UNIFIED IDEOGRAPH-4E00", t.get(0x4E00, &buf).name);
    try std.testing.expectEqualStrings("HANGUL SYLLABLE GA", t.get(0xAC00, &buf).name);
    try std.testing.expectEqualStrings("HANGUL SYLLABLE HIH", t.get(0xD7A3, &buf).name);
    try std.testing.expectEqualStrings("Cn", t.get(0x378, &buf).category);
    try std.testing.expectEqualStrings("Basic Latin", t.blockOf('A').?.name);
}

test "words match the start of words" {
    const c: Char = .{ .code = 0x2192, .category = "Sm", .name = "RIGHTWARDS ARROW", .aliases = "RIGHT ARROW" };
    try std.testing.expect(matches(c, &.{ "arrow", "right" }));
    try std.testing.expect(!matches(c, &.{"wards"}));
    try std.testing.expect(!matches(c, &.{"left"}));
}

test "what may be printed" {
    const rlo: Char = .{ .code = 0x202E, .category = "Cf", .name = "RIGHT-TO-LEFT OVERRIDE" };
    try std.testing.expect(!rlo.printable());
    const esc: Char = .{ .code = 0x1B, .category = "Cc", .name = "ESCAPE" };
    try std.testing.expect(!esc.printable());
    const private: Char = .{ .code = 0xE000, .category = "Co", .name = "" };
    try std.testing.expect(private.printable());
}
