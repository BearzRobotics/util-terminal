// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Every tag in an audio file as (group, key, value) entries, custom ones
//! included: all the ID3v2 frames (and ID3v1), every Vorbis comment of FLAC
//! and Ogg, every WAV INFO item. Frames that hold pictures or other binary
//! data are listed by name and size only. Bounds as in `info.zig`; the
//! entries are cleaned by `meta.List`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const info_mod = @import("info.zig");
const meta = @import("../meta.zig");

/// `head` and `tail` are the bytes `info.read` was given.
pub fn collect(arena: Allocator, head: []const u8, tail: []const u8, info: info_mod.Info) Allocator.Error![]const meta.Entry {
    var l = meta.List.init(arena);
    switch (info.format) {
        .wav => try wav(&l, head),
        .flac => try flac(&l, head),
        .ogg => try ogg(&l, head),
        .mp3 => {
            try id3v2(&l, head);
            try id3v1(&l, tail);
        },
    }
    return l.items.items;
}

fn le32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}

// ---------------------------------------------------------------- Vorbis

fn vorbis(l: *meta.List, b: []const u8) Allocator.Error!void {
    if (b.len < 8) return;
    const vlen = le32(b, 0);
    if (vlen > b.len - 4) return;
    try l.add("vorbis", "vendor", b[4..][0..vlen]);
    var o: usize = 4 + vlen;
    if (o + 4 > b.len) return;
    var count = le32(b, o);
    o += 4;
    if (count > 4096) count = 4096;
    while (count > 0 and o + 4 <= b.len and !l.full()) : (count -= 1) {
        const n = le32(b, o);
        o += 4;
        if (n > b.len - o) return;
        const item = b[o..][0..n];
        o += n;
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        const key = item[0..eq];
        if (std.ascii.eqlIgnoreCase(key, "metadata_block_picture")) {
            try l.addFmt("vorbis", key, "picture, {d} bytes (base64)", .{item.len - eq - 1});
            continue;
        }
        try l.add("vorbis", key, item[eq + 1 ..]);
    }
}

fn flac(l: *meta.List, b: []const u8) Allocator.Error!void {
    var o: usize = 4;
    while (o + 4 <= b.len) {
        const hdr = b[o];
        const kind = hdr & 0x7F;
        const len = (@as(usize, b[o + 1]) << 16) | (@as(usize, b[o + 2]) << 8) | b[o + 3];
        const body = o + 4;
        const have = @min(len, b.len - body);
        if (kind == 4 and have == len) try vorbis(l, b[body..][0..len]);
        if (kind == 6) try l.addFmt("flac", "PICTURE", "{d} bytes", .{len});
        if (kind == 5) try l.addFmt("flac", "CUESHEET", "{d} bytes", .{len});
        if (hdr & 0x80 != 0 or body + len > b.len) break;
        o = body + len;
    }
}

fn ogg(l: *meta.List, b: []const u8) Allocator.Error!void {
    const pk = try info_mod.oggPackets(l.arena, b);
    if (pk.done < 2) return;
    const second = pk.data[1].items;
    if (second.len > 7 and std.mem.eql(u8, second[0..7], "\x03vorbis")) try vorbis(l, second[7..]);
    if (second.len > 8 and std.mem.eql(u8, second[0..8], "OpusTags")) try vorbis(l, second[8..]);
}

// ---------------------------------------------------------------- WAV

fn wav(l: *meta.List, b: []const u8) Allocator.Error!void {
    var o: usize = 12;
    while (o + 8 <= b.len and !l.full()) {
        const id = b[o..][0..4];
        const len: u64 = le32(b, o + 4);
        const body = o + 8;
        if (std.mem.eql(u8, id, "LIST") and len >= 4 and body + 4 <= b.len and std.mem.eql(u8, b[body..][0..4], "INFO")) {
            const end = @min(b.len, body + len);
            var p = body + 4;
            while (p + 8 <= end) {
                const slen = le32(b, p + 4);
                const sb = p + 8;
                if (slen > end - sb) break;
                try l.add("wav", b[p..][0..4], b[sb..][0..slen]);
                p = sb + slen + (slen & 1);
            }
        } else if (!std.mem.eql(u8, id, "data") and !std.mem.eql(u8, id, "fmt ") and !std.mem.eql(u8, id, "LIST")) {
            try l.addFmt("wav", id, "chunk, {d} bytes", .{len});
        }
        const next = body + len + (len & 1);
        if (next > b.len) break;
        o = @intCast(next);
    }
}

// ---------------------------------------------------------------- ID3

/// Splits text at its terminator (one zero byte, two for UTF-16): the part
/// before and the part after. No terminator: all of it, and nothing after.
fn splitTerm(text: []const u8, enc: u8) struct { []const u8, []const u8 } {
    if (enc == 1 or enc == 2) {
        var i: usize = 0;
        while (i + 1 < text.len) : (i += 2) {
            if (text[i] == 0 and text[i + 1] == 0) return .{ text[0..i], text[i + 2 ..] };
        }
        return .{ text, &.{} };
    }
    const z = std.mem.indexOfScalar(u8, text, 0) orelse return .{ text, &.{} };
    return .{ text[0..z], text[z + 1 ..] };
}

/// Text in `enc` (the ID3 encoding byte) as UTF-8.
fn decode(arena: Allocator, enc: u8, text: []const u8) Allocator.Error![]const u8 {
    var tmp: std.ArrayList(u8) = .empty;
    try tmp.append(arena, enc);
    try tmp.appendSlice(arena, text);
    return (try info_mod.id3Text(arena, tmp.items)) orelse "";
}

fn frame(l: *meta.List, id: []const u8, fb: []const u8) Allocator.Error!void {
    const arena = l.arena;
    const eql = std.mem.eql;
    if (fb.len == 0) return;
    const is_text = id[0] == 'T' and !eql(u8, id, "TXXX") and !eql(u8, id, "TXX");
    const is_url = id[0] == 'W' and !eql(u8, id, "WXXX") and !eql(u8, id, "WXX");
    if (is_text) {
        // Several values are separated by a terminator; list each.
        const enc = fb[0];
        var rest = fb[1..];
        while (rest.len > 0) {
            const part = splitTerm(rest, enc);
            try l.add("id3", id, try decode(arena, enc, part[0]));
            rest = part[1];
        }
    } else if (eql(u8, id, "TXXX") or eql(u8, id, "TXX") or eql(u8, id, "WXXX") or eql(u8, id, "WXX")) {
        const enc = fb[0];
        const d = splitTerm(fb[1..], enc);
        const key = try decode(arena, enc, d[0]);
        const value = if (id[0] == 'W') d[1] else try decode(arena, enc, d[1]);
        try l.add("id3", if (key.len > 0) key else id, value);
    } else if (is_url) {
        try l.add("id3", id, fb);
    } else if (eql(u8, id, "COMM") or eql(u8, id, "COM") or eql(u8, id, "USLT") or eql(u8, id, "ULT")) {
        if (fb.len < 4) return;
        const enc = fb[0];
        const d = splitTerm(fb[4..], enc);
        const desc = try decode(arena, enc, d[0]);
        const key = if (desc.len > 0) try std.fmt.allocPrint(arena, "{s}:{s}", .{ id, desc }) else id;
        try l.add("id3", key, try decode(arena, enc, d[1]));
    } else if (eql(u8, id, "PRIV") or eql(u8, id, "UFID")) {
        const z = std.mem.indexOfScalar(u8, fb, 0) orelse return;
        const owner = try std.fmt.allocPrint(arena, "{s}:{s}", .{ id, fb[0..z] });
        try l.addFmt("id3", owner, "{d} bytes", .{fb.len - z - 1});
    } else if (eql(u8, id, "APIC") or eql(u8, id, "PIC") or eql(u8, id, "GEOB") or eql(u8, id, "GEO")) {
        try l.addFmt("id3", id, "{d} bytes", .{fb.len});
    } else {
        try l.addFmt("id3", id, "frame, {d} bytes", .{fb.len});
    }
}

fn id3v2(l: *meta.List, b: []const u8) Allocator.Error!void {
    if (b.len < 10 or !std.mem.eql(u8, b[0..3], "ID3")) return;
    const ver = b[3];
    if (ver < 2 or ver > 4) return;
    const flags = b[5];
    const end = 10 + @as(usize, info_mod.syncsafe(b[6..10]));
    var o: usize = 10;
    if (flags & 0x40 != 0 and ver >= 3 and o + 4 <= b.len) {
        o += if (ver == 4) info_mod.syncsafe(b[o..][0..4]) else 4 + @as(usize, std.mem.readInt(u32, b[o..][0..4], .big));
    }
    const limit = @min(end, b.len);
    const idlen: usize = if (ver == 2) 3 else 4;
    const hlen: usize = if (ver == 2) 6 else 10;
    while (o + hlen <= limit and !l.full()) {
        if (b[o] == 0) break;
        const id = b[o..][0..idlen];
        const flen: usize = switch (ver) {
            2 => (@as(usize, b[o + 3]) << 16) | (@as(usize, b[o + 4]) << 8) | b[o + 5],
            3 => std.mem.readInt(u32, b[o + 4 ..][0..4], .big),
            else => info_mod.syncsafe(b[o + 4 ..][0..4]),
        };
        const body = o + hlen;
        if (flen > limit - body) break;
        try frame(l, id, b[body..][0..flen]);
        o = body + flen;
    }
}

fn id3v1(l: *meta.List, tail: []const u8) Allocator.Error!void {
    if (tail.len < 128) return;
    const t = tail[tail.len - 128 ..];
    if (!std.mem.eql(u8, t[0..3], "TAG")) return;
    try l.add("id3v1", "title", (try info_mod.latin1(l.arena, t[3..33])) orelse "");
    try l.add("id3v1", "artist", (try info_mod.latin1(l.arena, t[33..63])) orelse "");
    try l.add("id3v1", "album", (try info_mod.latin1(l.arena, t[63..93])) orelse "");
    try l.add("id3v1", "year", (try info_mod.latin1(l.arena, t[93..97])) orelse "");
    // A zero before the last two bytes of the comment marks ID3v1.1's track.
    if (t[125] == 0 and t[126] != 0) {
        try l.add("id3v1", "comment", (try info_mod.latin1(l.arena, t[97..125])) orelse "");
        try l.addFmt("id3v1", "track", "{d}", .{t[126]});
    } else try l.add("id3v1", "comment", (try info_mod.latin1(l.arena, t[97..127])) orelse "");
    try l.addFmt("id3v1", "genre", "{d}", .{t[127]});
}

// ---------------------------------------------------------------- tests

fn find(entries: []const meta.Entry, key: []const u8) ?[]const u8 {
    for (entries) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
    return null;
}

test "ID3v2.3: text, TXXX, COMM, PRIV and a picture, with Latin-1 and UTF-16" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: std.ArrayList(u8) = .empty;
    const add = struct {
        fn frame(al: Allocator, out: *std.ArrayList(u8), id: []const u8, body: []const u8) !void {
            try out.appendSlice(al, id);
            var n: [4]u8 = undefined;
            std.mem.writeInt(u32, &n, @intCast(body.len), .big);
            try out.appendSlice(al, &n);
            try out.appendSlice(al, "\x00\x00");
            try out.appendSlice(al, body);
        }
    };
    try add.frame(a, &f, "TIT2", "\x00Song");
    try add.frame(a, &f, "TXXX", "\x00MOOD\x00calm");
    try add.frame(a, &f, "TXXX", "\x01\xFF\xFEM\x00D\x00\x00\x00\xFF\xFEh\x00i\x00");
    try add.frame(a, &f, "COMM", "\x00eng\x00note\x00hello");
    try add.frame(a, &f, "PRIV", "owner@x\x00\x01\x02\x03");
    try add.frame(a, &f, "APIC", "\x00image/png\x00\x03\x00PNGDATA");
    try add.frame(a, &f, "WXXX", "\x00site\x00https://example.org");
    var tag: std.ArrayList(u8) = .empty;
    try tag.appendSlice(a, "ID3\x03\x00\x00");
    const len = f.items.len;
    try tag.appendSlice(a, &[_]u8{ @intCast(len >> 21 & 0x7F), @intCast(len >> 14 & 0x7F), @intCast(len >> 7 & 0x7F), @intCast(len & 0x7F) });
    try tag.appendSlice(a, f.items);
    const e = try collect(a, tag.items, &.{}, .{ .format = .mp3, .codec = "mp3" });
    try std.testing.expectEqualStrings("Song", find(e, "TIT2").?);
    try std.testing.expectEqualStrings("calm", find(e, "MOOD").?);
    try std.testing.expectEqualStrings("hi", find(e, "MD").?);
    try std.testing.expectEqualStrings("hello", find(e, "COMM:note").?);
    try std.testing.expectEqualStrings("3 bytes", find(e, "PRIV:owner@x").?);
    try std.testing.expect(find(e, "APIC") != null);
    try std.testing.expectEqualStrings("https://example.org", find(e, "site").?);
}

test "FLAC and Ogg: every Vorbis comment, custom keys too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const comment = "\x03\x00\x00\x00abc\x02\x00\x00\x00\x07\x00\x00\x00TITLE=X\x0c\x00\x00\x00MYKEY=value 1";
    var f: std.ArrayList(u8) = .empty;
    try f.appendSlice(a, "fLaC\x84\x00\x00");
    try f.append(a, comment.len);
    try f.appendSlice(a, comment);
    const e = try collect(a, f.items, &.{}, .{ .format = .flac, .codec = "flac" });
    try std.testing.expectEqualStrings("abc", find(e, "vendor").?);
    try std.testing.expectEqualStrings("value 1", find(e, "MYKEY").?);
    try std.testing.expectEqualStrings("X", find(e, "TITLE").?);
}

test "WAV: INFO items and unknown chunks, and ID3v1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = "RIFF\x00\x00\x00\x00WAVEbext\x04\x00\x00\x00abcdLIST\x10\x00\x00\x00INFOISFT\x04\x00\x00\x00Zig\x00";
    const e = try collect(a, w, &.{}, .{ .format = .wav, .codec = "pcm" });
    try std.testing.expectEqualStrings("Zig", find(e, "ISFT").?);
    try std.testing.expectEqualStrings("chunk, 4 bytes", find(e, "bext").?);
    var t: [128]u8 = @splat(0);
    @memcpy(t[0..3], "TAG");
    @memcpy(t[3..8], "Title");
    t[126] = 5;
    const v1 = try collect(a, "", &t, .{ .format = .mp3, .codec = "mp3" });
    try std.testing.expectEqualStrings("Title", find(v1, "title").?);
    try std.testing.expectEqualStrings("5", find(v1, "track").?);
}
