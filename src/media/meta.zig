// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! All the metadata of a file as a flat list of (group, key, value) entries,
//! and a way to search it. Each format reader fills the list with everything
//! it can read, including keys it has no name for, so that a search can find
//! custom metadata (a PNG text chunk, an XMP property, an ID3 TXXX frame, a
//! PDF's own Info keys).
//!
//! Everything in a file is untrusted: `List.add` cleans each key and value
//! (no control characters, no C1 controls, no bidirectional overrides, bad
//! UTF-8 becomes `?`), cuts long values and stops at `max_entries`, so that
//! the list is safe to print on a terminal and bounded in size.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = @import("util_core").json;

pub const Entry = struct {
    /// Where it was stored: "exif", "xmp", "png", "iptc", "id3", ... A
    /// literal, not owned.
    group: []const u8,
    key: []const u8,
    value: []const u8,
};

pub const max_entries = 1024;
pub const max_value = 2048;
pub const max_key = 128;

/// `raw` as one line of safe UTF-8, at most `limit` bytes, trimmed.
pub fn clean(arena: Allocator, raw: []const u8, limit: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Strings are often stored NUL-terminated or padded with NULs.
    const raw_end = std.mem.trimEnd(u8, raw, "\x00");
    return cleanBytes(arena, &out, raw_end, limit);
}

fn cleanBytes(arena: Allocator, out: *std.ArrayList(u8), raw: []const u8, limit: usize) Allocator.Error![]const u8 {
    var i: usize = 0;
    while (i < raw.len and out.items.len < limit) {
        const c = raw[i];
        if (c < 0x80) {
            try out.append(arena, if (c == '\t' or c == '\n' or c == '\r') ' ' else if (c < 0x20 or c == 0x7f) '?' else c);
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch {
            try out.append(arena, '?');
            i += 1;
            continue;
        };
        if (i + n > raw.len) {
            try out.append(arena, '?');
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(raw[i..][0..n]) catch {
            try out.append(arena, '?');
            i += 1;
            continue;
        };
        // C1 controls (CSI, OSC and friends in the terminals that read them),
        // line and paragraph separators, and bidirectional overrides.
        const bad = cp < 0xA0 or cp == 0x2028 or cp == 0x2029 or (cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2066 and cp <= 0x2069);
        if (bad) try out.append(arena, '?') else try out.appendSlice(arena, raw[i..][0..n]);
        i += n;
    }
    return std.mem.trim(u8, out.items, " ");
}

pub const List = struct {
    arena: Allocator,
    items: std.ArrayList(Entry) = .empty,

    pub fn init(arena: Allocator) List {
        return .{ .arena = arena };
    }

    /// Add an entry. Empty values and empty keys are dropped, and so is
    /// everything past `max_entries`.
    pub fn add(l: *List, group: []const u8, key: []const u8, raw: []const u8) Allocator.Error!void {
        if (l.items.items.len >= max_entries) return;
        const v = try clean(l.arena, raw, max_value);
        if (v.len == 0) return;
        const k = try clean(l.arena, key, max_key);
        if (k.len == 0) return;
        try l.items.append(l.arena, .{ .group = group, .key = k, .value = v });
    }

    pub fn addFmt(l: *List, group: []const u8, key: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const text = try std.fmt.allocPrint(l.arena, fmt, args);
        try l.add(group, key, text);
    }

    pub fn full(l: *const List) bool {
        return l.items.items.len >= max_entries;
    }
};

// ---- searching ----

/// One search term. `key` is a pattern for the key (case is ignored, `*`
/// matches any run of characters, and `group:key` names the group as well);
/// null matches every key. `value` is text the value must contain (case
/// ignored); null matches every value.
pub const Query = struct {
    key: ?[]const u8 = null,
    value: ?[]const u8 = null,
};

/// `KEY`, `KEY=TEXT` or `=TEXT` (text in any value). Null for an empty term.
pub fn parseQuery(text: []const u8) ?Query {
    if (text.len == 0) return null;
    if (std.mem.indexOfScalar(u8, text, '=')) |eq| {
        const key = text[0..eq];
        const value = text[eq + 1 ..];
        return .{ .key = if (key.len == 0) null else key, .value = if (value.len == 0) null else value };
    }
    return .{ .key = text };
}

/// Whether `text` fits `pattern`, ignoring case, where `*` stands for any
/// run of characters (also none).
pub fn wild(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = t;
        } else if (p < pattern.len and std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t])) {
            p += 1;
            t += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            t = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn keyFits(pattern: []const u8, e: Entry) bool {
    if (wild(pattern, e.key)) return true;
    if (std.mem.indexOfScalar(u8, pattern, ':') == null) return false;
    var buf: [max_key + 32]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "{s}:{s}", .{ e.group, e.key }) catch return false;
    return wild(pattern, full);
}

/// The lower case of a letter of the scripts people tag their music in: Latin
/// (with the supplements and Extended-A), Greek and Cyrillic; any other code
/// point is its own.
fn foldCp(c: u21) u21 {
    return switch (c) {
        'A'...'Z' => c + 32,
        0xC0...0xD6, 0xD8...0xDE => c + 32,
        0x100...0x137, 0x14A...0x177 => if (c % 2 == 0) c + 1 else c,
        0x139...0x148, 0x179...0x17E => if (c % 2 == 1) c + 1 else c,
        0x178 => 0xFF,
        0x386 => 0x3AC,
        0x388...0x38A => c + 37,
        0x38C => 0x3CC,
        0x38E, 0x38F => c + 63,
        0x391...0x3A1, 0x3A3...0x3AB => c + 32,
        0x400...0x40F => c + 80,
        0x410...0x42F => c + 32,
        0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F => if (c % 2 == 0) c + 1 else c,
        else => c,
    };
}

/// Whether `text` begins with `pat`, letters of either case being the same.
/// Bytes that are not UTF-8 stand for themselves.
fn startsWithFolded(text: []const u8, pat: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (j < pat.len) {
        if (i >= text.len) return false;
        const a = nextCp(text, i);
        const b = nextCp(pat, j);
        if (foldCp(a.cp) != foldCp(b.cp)) return false;
        i += a.len;
        j += b.len;
    }
    return true;
}

fn nextCp(s: []const u8, at: usize) struct { cp: u21, len: usize } {
    const n = std.unicode.utf8ByteSequenceLength(s[at]) catch return .{ .cp = s[at], .len = 1 };
    if (at + n > s.len) return .{ .cp = s[at], .len = 1 };
    const cp = std.unicode.utf8Decode(s[at..][0..n]) catch return .{ .cp = s[at], .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// Whether `hay` holds `needle`, ignoring case (of Latin, Greek and Cyrillic
/// letters).
pub fn containsFold(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var i: usize = 0;
    while (i < hay.len) {
        if (startsWithFolded(hay[i..], needle)) return true;
        i += nextCp(hay, i).len;
    }
    return false;
}

test "case is ignored beyond ASCII" {
    try std.testing.expect(containsFold("ÉTÉ Ænima", "été"));
    try std.testing.expect(containsFold("été", "ÉTÉ"));
    try std.testing.expect(containsFold("ПРИВЕТ мир", "привет"));
    try std.testing.expect(containsFold("ΑΘΗΝΑ", "αθηνα"));
    try std.testing.expect(!containsFold("été", "ete"));
    try std.testing.expect(containsFold("abc", ""));
}

pub fn entryMatches(q: Query, e: Entry) bool {
    if (q.key) |k| if (!keyFits(k, e)) return false;
    if (q.value) |v| if (!containsFold(e.value, v)) return false;
    return true;
}

/// Every query is met by at least one entry.
pub fn matchesAll(entries: []const Entry, queries: []const Query) bool {
    for (queries) |q| {
        var found = false;
        for (entries) |e| if (entryMatches(q, e)) {
            found = true;
            break;
        };
        if (!found) return false;
    }
    return true;
}

// ---- output ----

/// `[group] key: value`, one per line. Entries are already clean.
pub fn writeText(w: *Io.Writer, entries: []const Entry, indent: []const u8) Io.Writer.Error!void {
    for (entries) |e| try w.print("{s}[{s}] {s}: {s}\n", .{ indent, e.group, e.key, e.value });
}

/// A JSON array of `{"group":..,"key":..,"value":..}`.
pub fn writeJson(w: *Io.Writer, entries: []const Entry) Io.Writer.Error!void {
    try w.writeByte('[');
    for (entries, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"group\":");
        try json.writeString(w, e.group);
        try w.writeAll(",\"key\":");
        try json.writeString(w, e.key);
        try w.writeAll(",\"value\":");
        try json.writeString(w, e.value);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

// ---- XMP ----

/// The properties of an XMP packet (the XML in `x:xmpmeta`), as entries of
/// group "xmp": simple properties written as attributes or as elements with
/// text, and the items of lists (`rdf:li`) joined by ", " under the name of
/// the list. This is not an XML parser: it reads the shapes XMP is written
/// in and ignores the rest. Entities are decoded.
pub fn addXmp(l: *List, packet: []const u8) Allocator.Error!void {
    var i: usize = 0;
    var items: std.ArrayList(u8) = .empty;
    var list_name: ?[]const u8 = null;
    while (i < packet.len and !l.full()) {
        const lt = std.mem.indexOfScalarPos(u8, packet, i, '<') orelse break;
        i = lt + 1;
        if (i >= packet.len) break;
        if (packet[i] == '?' or packet[i] == '!') {
            // Declaration, comment or CDATA: skip to the closing '>'.
            const end = std.mem.indexOfScalarPos(u8, packet, i, '>') orelse break;
            i = end + 1;
            continue;
        }
        const closing = packet[i] == '/';
        if (closing) i += 1;
        const name_start = i;
        while (i < packet.len and !std.ascii.isWhitespace(packet[i]) and packet[i] != '>' and packet[i] != '/') i += 1;
        const name = packet[name_start..i];
        if (closing) {
            const end = std.mem.indexOfScalarPos(u8, packet, i, '>') orelse break;
            i = end + 1;
            if (list_name != null and (std.mem.eql(u8, name, "rdf:Bag") or std.mem.eql(u8, name, "rdf:Seq") or std.mem.eql(u8, name, "rdf:Alt"))) {
                if (items.items.len > 0) try l.add("xmp", list_name.?, items.items);
                items.clearRetainingCapacity();
                list_name = null;
            }
            continue;
        }
        // Attributes, up to '>' or '/>'.
        var self_closing = false;
        while (i < packet.len) {
            while (i < packet.len and std.ascii.isWhitespace(packet[i])) i += 1;
            if (i >= packet.len) break;
            if (packet[i] == '>') {
                i += 1;
                break;
            }
            if (packet[i] == '/') {
                self_closing = true;
                i += 1;
                continue;
            }
            const a_start = i;
            while (i < packet.len and packet[i] != '=' and packet[i] != '>' and !std.ascii.isWhitespace(packet[i])) i += 1;
            const attr = packet[a_start..i];
            if (i >= packet.len or packet[i] != '=') continue;
            i += 1;
            if (i >= packet.len or (packet[i] != '"' and packet[i] != '\'')) continue;
            const q = packet[i];
            const v_end = std.mem.indexOfScalarPos(u8, packet, i + 1, q) orelse {
                i = packet.len;
                break;
            };
            const value = packet[i + 1 .. v_end];
            i = v_end + 1;
            if (std.mem.indexOfScalar(u8, attr, ':') == null) continue;
            if (std.mem.startsWith(u8, attr, "xmlns") or std.mem.startsWith(u8, attr, "x:") or std.mem.startsWith(u8, attr, "xml:") or std.mem.eql(u8, attr, "rdf:about")) continue;
            const decoded = try decode(l.arena, value);
            try l.add("xmp", attr, decoded);
        }
        if (std.mem.eql(u8, name, "rdf:li")) {
            // A list item: its text is the next run up to '<'.
            if (!self_closing) {
                const end = std.mem.indexOfScalarPos(u8, packet, i, '<') orelse packet.len;
                const text = std.mem.trim(u8, packet[i..end], " \t\r\n");
                if (text.len > 0 and list_name != null) {
                    if (items.items.len > 0) try items.appendSlice(l.arena, ", ");
                    try items.appendSlice(l.arena, try decode(l.arena, text));
                }
            }
            continue;
        }
        const is_container = std.mem.startsWith(u8, name, "rdf:") or std.mem.startsWith(u8, name, "x:");
        if (!is_container and std.mem.indexOfScalar(u8, name, ':') != null and !self_closing) {
            // A property element: text, or a list inside it.
            const end = std.mem.indexOfScalarPos(u8, packet, i, '<') orelse packet.len;
            const text = std.mem.trim(u8, packet[i..end], " \t\r\n");
            if (text.len > 0) {
                try l.add("xmp", name, try decode(l.arena, text));
            } else {
                list_name = name;
                items.clearRetainingCapacity();
            }
        }
    }
}

/// `text` with the five XML entities and numeric references decoded.
fn decode(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '&') if (std.mem.indexOfScalarPos(u8, text[0..@min(text.len, i + 11)], i, ';')) |semi| if (semi - i <= 10) {
            const ent = text[i + 1 .. semi];
            const named: ?u8 = if (std.mem.eql(u8, ent, "amp")) '&' else if (std.mem.eql(u8, ent, "lt")) '<' else if (std.mem.eql(u8, ent, "gt")) '>' else if (std.mem.eql(u8, ent, "quot")) '"' else if (std.mem.eql(u8, ent, "apos")) '\'' else null;
            if (named) |c| {
                try out.append(arena, c);
                i = semi + 1;
                continue;
            }
            if (ent.len > 1 and ent[0] == '#') {
                const cp = (if (ent[1] == 'x') std.fmt.parseInt(u21, ent[2..], 16) else std.fmt.parseInt(u21, ent[1..], 10)) catch null;
                if (cp) |c| {
                    var b: [4]u8 = undefined;
                    if (std.unicode.utf8Encode(c, &b)) |n| {
                        try out.appendSlice(arena, b[0..n]);
                        i = semi + 1;
                        continue;
                    } else |_| {}
                }
            }
        };
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

// ---- tests ----

test "clean keeps text, makes one line, and removes controls and C1" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("a b?c", try clean(a, "a\nb\x1bc", 100));
    try t.expectEqualStrings("caf\u{e9}", try clean(a, "caf\u{e9}", 100));
    // U+009B is a CSI in some terminals; U+202E reverses what follows.
    try t.expectEqualStrings("x?y?z", try clean(a, "x\u{9b}y\u{202e}z", 100));
    try t.expectEqualStrings("a?b", try clean(a, "a\xffb", 100));
    try t.expectEqualStrings("abc", try clean(a, "  abcdef", 5));
    // Terminating and padding NULs are not part of the text; an inner one is.
    try t.expectEqualStrings("Zig", try clean(a, "Zig\x00\x00", 100));
    try t.expectEqualStrings("a?b", try clean(a, "a\x00b\x00", 100));
}

test "wild matches ignoring case, with stars" {
    const t = std.testing;
    try t.expect(wild("make", "Make"));
    try t.expect(wild("dc:*", "dc:creator"));
    try t.expect(wild("*creator*", "xmp:CreatorTool"));
    try t.expect(wild("a*b*c", "aXXbYYc"));
    try t.expect(!wild("a*b*c", "aXXbYY"));
    try t.expect(!wild("make", "makes"));
    try t.expect(wild("*", ""));
}

test "queries: a key, a key with text, text anywhere, and all of them" {
    const t = std.testing;
    const e = [_]Entry{
        .{ .group = "png", .key = "Author", .value = "Ada Lovelace" },
        .{ .group = "xmp", .key = "dc:subject", .value = "red, blue" },
    };
    try t.expect(matchesAll(&e, &.{parseQuery("author").?}));
    try t.expect(matchesAll(&e, &.{parseQuery("author=lovelace").?}));
    try t.expect(!matchesAll(&e, &.{parseQuery("author=turing").?}));
    try t.expect(matchesAll(&e, &.{parseQuery("=BLUE").?}));
    try t.expect(matchesAll(&e, &.{parseQuery("xmp:dc:*").?}));
    try t.expect(!matchesAll(&e, &.{parseQuery("png:dc:subject").?}));
    try t.expect(matchesAll(&e, &.{ parseQuery("author").?, parseQuery("dc:subject=red").? }));
    try t.expect(!matchesAll(&e, &.{ parseQuery("author").?, parseQuery("title").? }));
    try t.expect(parseQuery("") == null);
}

test "XMP: attributes, simple elements and lists" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var l = List.init(arena.allocator());
    try addXmp(&l,
        \\<?xpacket begin="" id="W5M0"?>
        \\<x:xmpmeta xmlns:x="adobe:ns:meta/">
        \\ <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        \\  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:CreatorTool="Gimp &amp; Co" xmp:Rating="4">
        \\   <dc:title><rdf:Alt><rdf:li xml:lang="x-default">Sunset</rdf:li></rdf:Alt></dc:title>
        \\   <dc:subject><rdf:Bag><rdf:li>red</rdf:li><rdf:li>blue</rdf:li></rdf:Bag></dc:subject>
        \\   <photoshop:City>Oslo</photoshop:City>
        \\  </rdf:Description>
        \\ </rdf:RDF>
        \\</x:xmpmeta>
    );
    const got = l.items.items;
    try t.expectEqual(@as(usize, 5), got.len);
    try t.expectEqualStrings("xmp:CreatorTool", got[0].key);
    try t.expectEqualStrings("Gimp & Co", got[0].value);
    try t.expectEqualStrings("xmp:Rating", got[1].key);
    try t.expectEqualStrings("dc:title", got[2].key);
    try t.expectEqualStrings("Sunset", got[2].value);
    try t.expectEqualStrings("dc:subject", got[3].key);
    try t.expectEqualStrings("red, blue", got[3].value);
    try t.expectEqualStrings("photoshop:City", got[4].key);
    try t.expectEqualStrings("Oslo", got[4].value);
}

test "the list stops at max_entries and drops empty values" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var l = List.init(arena.allocator());
    try l.add("x", "empty", "   ");
    try t.expectEqual(@as(usize, 0), l.items.items.len);
    for (0..max_entries + 10) |_| try l.add("x", "k", "v");
    try t.expectEqual(@as(usize, max_entries), l.items.items.len);
}

test "JSON output escapes and is an array" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeJson(&w, &.{.{ .group = "png", .key = "k\"", .value = "v" }});
    try t.expectEqualStrings("[{\"group\":\"png\",\"key\":\"k\\\"\",\"value\":\"v\"}]", w.buffered());
}
