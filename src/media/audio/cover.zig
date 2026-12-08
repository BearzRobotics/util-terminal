// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Finding the cover picture inside an audio file's tags: FLAC picture
//! blocks, ID3v2 APIC/PIC frames (MP3), and METADATA_BLOCK_PICTURE comments
//! (Ogg Vorbis and Opus). The picture bytes are returned as they are; nothing
//! here decodes an image. Knows nothing about terminals.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Cover = struct {
    /// What the tag says the picture is ("image/jpeg"); may be wrong or empty.
    mime: []const u8,
    /// ID3 picture type: 3 is the front cover, 0 other.
    kind: u8,
    /// The picture file's bytes. Borrowed from the input or from the arena.
    data: []const u8,
};

/// The front cover if the file has one, else its first picture. `bytes` is the
/// whole file (or at least all of its tags). Memory for pictures that had to
/// be decoded (Ogg) comes from `arena`.
pub fn find(arena: Allocator, bytes: []const u8) Allocator.Error!?Cover {
    var best: ?Cover = null;
    var it: Pictures = .{ .arena = arena, .bytes = bytes };
    while (try it.next()) |c| {
        if (best == null) best = c;
        if (c.kind == 3) return c;
    }
    return best;
}

/// Pictures in the order the file holds them.
pub const Pictures = struct {
    arena: Allocator,
    bytes: []const u8,
    state: u32 = 0,
    pos: usize = 0,
    // ID3 state
    id3_body: []const u8 = &.{},
    id3_ver: u8 = 0,
    // Ogg state
    comments: []const u8 = &.{},
    remaining: u32 = 0,

    pub fn next(it: *Pictures) Allocator.Error!?Cover {
        if (it.state == 0) {
            it.state = 1;
            const b = it.bytes;
            if (b.len >= 4 and std.mem.eql(u8, b[0..4], "fLaC")) {
                it.state = 10;
                it.pos = 4;
            } else if (b.len >= 10 and std.mem.eql(u8, b[0..3], "ID3")) {
                it.state = 20;
                try it.startId3();
            } else if (b.len >= 4 and std.mem.eql(u8, b[0..4], "OggS")) {
                it.state = 30;
                try it.startOgg();
            } else return null;
        }
        switch (it.state) {
            10 => return it.nextFlac(),
            20 => return try it.nextId3(),
            30 => return try it.nextOgg(),
            else => return null,
        }
    }

    // ---- FLAC ----

    fn nextFlac(it: *Pictures) ?Cover {
        const b = it.bytes;
        while (it.pos + 4 <= b.len) {
            const last = b[it.pos] & 0x80 != 0;
            const kind = b[it.pos] & 0x7f;
            const len = (@as(usize, b[it.pos + 1]) << 16) | (@as(usize, b[it.pos + 2]) << 8) | b[it.pos + 3];
            const body = it.pos + 4;
            if (len > b.len - body) {
                it.state = 99;
                return null;
            }
            it.pos = body + len;
            if (kind == 6) if (parseFlacPicture(b[body..][0..len])) |c| {
                if (last) it.state = 99;
                return c;
            };
            if (last) {
                it.state = 99;
                return null;
            }
        }
        it.state = 99;
        return null;
    }

    // ---- ID3v2 ----

    fn startId3(it: *Pictures) Allocator.Error!void {
        const b = it.bytes;
        const ver = b[3];
        if (ver < 2 or ver > 4) {
            it.state = 99;
            return;
        }
        const flags = b[5];
        const tag_len = syncsafe(b[6..10]);
        const end = @min(b.len, 10 + @as(usize, tag_len));
        var body: []const u8 = b[10..end];
        // Whole-tag unsynchronisation (v2.2, v2.3).
        if (flags & 0x80 != 0 and ver < 4) body = try deunsync(it.arena, body);
        // Extended header (v2.3, v2.4).
        if (flags & 0x40 != 0 and ver >= 3 and body.len >= 4) {
            const skip: usize = if (ver == 4) syncsafe(body[0..4]) else 4 + @as(usize, std.mem.readInt(u32, body[0..4], .big));
            body = if (skip <= body.len) body[skip..] else &.{};
        }
        it.id3_body = body;
        it.id3_ver = ver;
        it.pos = 0;
    }

    fn nextId3(it: *Pictures) Allocator.Error!?Cover {
        const b = it.id3_body;
        const ver = it.id3_ver;
        const idlen: usize = if (ver == 2) 3 else 4;
        const hlen: usize = if (ver == 2) 6 else 10;
        while (it.pos + hlen <= b.len) {
            if (b[it.pos] == 0) break;
            const id = b[it.pos..][0..idlen];
            const flen: usize = switch (ver) {
                2 => (@as(usize, b[it.pos + 3]) << 16) | (@as(usize, b[it.pos + 4]) << 8) | b[it.pos + 5],
                3 => std.mem.readInt(u32, b[it.pos + 4 ..][0..4], .big),
                else => syncsafe(b[it.pos + 4 ..][0..4]),
            };
            const fflags: u8 = if (ver >= 3) b[it.pos + 9] else 0;
            const start = it.pos + hlen;
            if (flen > b.len - start) break;
            it.pos = start + flen;
            const is_pic = if (ver == 2) std.mem.eql(u8, id, "PIC") else std.mem.eql(u8, id, "APIC");
            if (!is_pic) continue;
            var frame = b[start..][0..flen];
            if (ver == 4) {
                if (fflags & 0x0c != 0) continue; // compressed or encrypted
                if (fflags & 0x01 != 0) {
                    if (frame.len < 4) continue;
                    frame = frame[4..];
                }
                if (fflags & 0x02 != 0) frame = try deunsync(it.arena, frame);
            } else if (ver == 3 and fflags & 0xc0 != 0) continue;
            if (parseId3Picture(frame, ver == 2)) |c| return c;
        }
        it.state = 99;
        return null;
    }

    // ---- Ogg ----

    fn startOgg(it: *Pictures) Allocator.Error!void {
        const pk = (try oggCommentPacket(it.arena, it.bytes)) orelse {
            it.state = 99;
            return;
        };
        if (pk.len > 7 and std.mem.eql(u8, pk[0..7], "\x03vorbis")) {
            it.comments = pk[7..];
        } else if (pk.len > 8 and std.mem.eql(u8, pk[0..8], "OpusTags")) {
            it.comments = pk[8..];
        } else {
            it.state = 99;
            return;
        }
        // Skip the vendor string; `pos` then points at the comment count.
        const b = it.comments;
        if (b.len < 8) {
            it.state = 99;
            return;
        }
        const vlen = std.mem.readInt(u32, b[0..4], .little);
        if (vlen > b.len - 4) {
            it.state = 99;
            return;
        }
        it.pos = 4 + vlen;
    }

    fn nextOgg(it: *Pictures) Allocator.Error!?Cover {
        const b = it.comments;
        if (it.pos == 0) return null;
        // The comment count is read once, on the first call.
        if (it.state == 30) {
            if (it.pos + 4 > b.len) {
                it.state = 99;
                return null;
            }
            const count = std.mem.readInt(u32, b[it.pos..][0..4], .little);
            it.pos += 4;
            it.state = 31;
            it.remaining = @min(count, 4096);
        }
        while (it.remaining > 0 and it.pos + 4 <= b.len) {
            it.remaining -= 1;
            const n = std.mem.readInt(u32, b[it.pos..][0..4], .little);
            it.pos += 4;
            if (n > b.len - it.pos) break;
            const item = b[it.pos..][0..n];
            it.pos += n;
            const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
            if (!std.ascii.eqlIgnoreCase(item[0..eq], "metadata_block_picture")) continue;
            const text = item[eq + 1 ..];
            const dec = std.base64.standard.Decoder;
            const size = dec.calcSizeForSlice(text) catch continue;
            if (size > 32 * 1024 * 1024) continue;
            const raw = try it.arena.alloc(u8, size);
            dec.decode(raw, text) catch continue;
            if (parseFlacPicture(raw)) |c| return c;
        }
        it.state = 99;
        return null;
    }

};

/// A FLAC METADATA_BLOCK_PICTURE body (also what Ogg comments carry, base64).
pub fn parseFlacPicture(b: []const u8) ?Cover {
    var o: usize = 0;
    const kind = readU32(b, &o) orelse return null;
    const mlen = readU32(b, &o) orelse return null;
    if (mlen > b.len - o) return null;
    const mime = b[o..][0..mlen];
    o += mlen;
    const dlen = readU32(b, &o) orelse return null;
    if (dlen > b.len - o) return null;
    o += dlen;
    // width, height, depth, colours
    inline for (0..4) |_| _ = readU32(b, &o) orelse return null;
    const n = readU32(b, &o) orelse return null;
    if (n > b.len - o) return null;
    return .{ .mime = mime, .kind = if (kind < 256) @intCast(kind) else 0, .data = b[o..][0..n] };
}

fn readU32(b: []const u8, o: *usize) ?u32 {
    if (o.* + 4 > b.len) return null;
    const v = std.mem.readInt(u32, b[o.*..][0..4], .big);
    o.* += 4;
    return v;
}

/// An ID3v2 APIC (or, for v2.2, PIC) frame body.
fn parseId3Picture(f: []const u8, v22: bool) ?Cover {
    if (f.len < 4) return null;
    const enc = f[0];
    var o: usize = 1;
    var mime: []const u8 = undefined;
    if (v22) {
        if (f.len < o + 3) return null;
        const fmt = f[o..][0..3];
        mime = if (std.ascii.eqlIgnoreCase(fmt, "PNG")) "image/png" else if (std.ascii.eqlIgnoreCase(fmt, "JPG")) "image/jpeg" else "";
        o += 3;
    } else {
        const end = std.mem.indexOfScalarPos(u8, f, o, 0) orelse return null;
        mime = f[o..end];
        o = end + 1;
    }
    if (o >= f.len) return null;
    const kind = f[o];
    o += 1;
    // The description ends with one zero byte, or two on a 2-byte boundary
    // for UTF-16.
    if (enc == 1 or enc == 2) {
        while (o + 2 <= f.len) : (o += 2) {
            if (f[o] == 0 and f[o + 1] == 0) {
                o += 2;
                break;
            }
        } else return null;
    } else {
        const end = std.mem.indexOfScalarPos(u8, f, o, 0) orelse return null;
        o = end + 1;
    }
    if (o > f.len) return null;
    return .{ .mime = mime, .kind = kind, .data = f[o..] };
}

fn syncsafe(b: []const u8) u32 {
    return (@as(u32, b[0] & 0x7f) << 21) | (@as(u32, b[1] & 0x7f) << 14) | (@as(u32, b[2] & 0x7f) << 7) | (b[3] & 0x7f);
}

/// Undo ID3 unsynchronisation: every `FF 00` was written for `FF`.
fn deunsync(arena: Allocator, b: []const u8) Allocator.Error![]const u8 {
    var out = try arena.alloc(u8, b.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < b.len) : (i += 1) {
        out[n] = b[i];
        n += 1;
        if (b[i] == 0xff and i + 1 < b.len and b[i + 1] == 0) i += 1;
    }
    return out[0..n];
}

/// The second packet of the first logical stream (the comment header), up to
/// 32 MiB; null if the file does not have one.
fn oggCommentPacket(arena: Allocator, b: []const u8) Allocator.Error!?[]const u8 {
    const limit = 32 * 1024 * 1024;
    var packet: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    var o: usize = 0;
    while (o + 27 <= b.len and std.mem.eql(u8, b[o..][0..4], "OggS")) {
        const nseg: usize = b[o + 26];
        if (o + 27 + nseg > b.len) return null;
        const table = b[o + 27 ..][0..nseg];
        var p = o + 27 + nseg;
        for (table) |seg| {
            if (p + seg > b.len) return null;
            if (index == 1) {
                if (packet.items.len + seg > limit) return null;
                try packet.appendSlice(arena, b[p..][0..seg]);
            }
            p += seg;
            if (seg < 255) {
                index += 1;
                if (index >= 2) return packet.items;
            }
        }
        o = p;
    }
    return null;
}

// ---------------------------------------------------------------- tests

fn be32(out: *std.ArrayList(u8), a: Allocator, v: u32) !void {
    var t: [4]u8 = undefined;
    std.mem.writeInt(u32, &t, v, .big);
    try out.appendSlice(a, &t);
}

fn flacPicture(a: Allocator, kind: u32, mime: []const u8, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try be32(&out, a, kind);
    try be32(&out, a, @intCast(mime.len));
    try out.appendSlice(a, mime);
    try be32(&out, a, 4);
    try out.appendSlice(a, "desc");
    for ([_]u32{ 2, 2, 24, 0 }) |v| try be32(&out, a, v);
    try be32(&out, a, @intCast(data.len));
    try out.appendSlice(a, data);
    return out.items;
}

test "FLAC: the front cover wins over an earlier picture" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var f: std.ArrayList(u8) = .empty;
    try f.appendSlice(a, "fLaC");
    const streaminfo = std.mem.zeroes([34]u8);
    try f.appendSlice(a, &.{ 0, 0, 0, 34 });
    try f.appendSlice(a, &streaminfo);
    const other = try flacPicture(a, 4, "image/png", "BACK");
    try f.appendSlice(a, &.{ 6, 0, 0, @intCast(other.len) });
    try f.appendSlice(a, other);
    const front = try flacPicture(a, 3, "image/jpeg", "FRONT");
    try f.appendSlice(a, &.{ 0x86, 0, 0, @intCast(front.len) });
    try f.appendSlice(a, front);
    const c = (try find(a, f.items)).?;
    try std.testing.expectEqualStrings("FRONT", c.data);
    try std.testing.expectEqualStrings("image/jpeg", c.mime);
    try std.testing.expectEqual(@as(u8, 3), c.kind);
}

test "FLAC: no picture, and cut-off blocks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expect((try find(a, "fLaC\x80\x00\x00\x00")) == null);
    try std.testing.expect((try find(a, "fLaC\x06\x00\xff\xff short")) == null);
    try std.testing.expect((try find(a, "not audio at all")) == null);
}

test "ID3v2.3 APIC with a UTF-16 description" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var frame: std.ArrayList(u8) = .empty;
    try frame.append(a, 1); // UTF-16 with BOM
    try frame.appendSlice(a, "image/png\x00");
    try frame.append(a, 3);
    try frame.appendSlice(a, &.{ 0xff, 0xfe, 'a', 0, 0, 0 }); // "a", terminated
    try frame.appendSlice(a, "PNGDATA");
    var tag: std.ArrayList(u8) = .empty;
    try tag.appendSlice(a, "ID3\x03\x00\x00");
    const body_len = 10 + frame.items.len;
    try tag.appendSlice(a, &.{ 0, 0, @intCast(body_len >> 7), @intCast(body_len & 0x7f) });
    try tag.appendSlice(a, "APIC");
    try be32(&tag, a, @intCast(frame.items.len));
    try tag.appendSlice(a, &.{ 0, 0 });
    try tag.appendSlice(a, frame.items);
    const c = (try find(a, tag.items)).?;
    try std.testing.expectEqualStrings("PNGDATA", c.data);
    try std.testing.expectEqualStrings("image/png", c.mime);
}

test "ID3v2.2 PIC with a Latin-1 description" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const frame = "\x00JPG\x03cover\x00JPEGDATA";
    var tag: std.ArrayList(u8) = .empty;
    try tag.appendSlice(a, "ID3\x02\x00\x00");
    const body_len = 6 + frame.len;
    try tag.appendSlice(a, &.{ 0, 0, @intCast(body_len >> 7), @intCast(body_len & 0x7f) });
    try tag.appendSlice(a, "PIC");
    try tag.appendSlice(a, &.{ 0, 0, @intCast(frame.len) });
    try tag.appendSlice(a, frame);
    const c = (try find(a, tag.items)).?;
    try std.testing.expectEqualStrings("JPEGDATA", c.data);
    try std.testing.expectEqualStrings("image/jpeg", c.mime);
}

test "Ogg: a METADATA_BLOCK_PICTURE comment in the second packet" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pic = try flacPicture(a, 3, "image/png", "OGGPIC");
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(pic.len));
    _ = enc.encode(b64, pic);
    var comment: std.ArrayList(u8) = .empty;
    try comment.appendSlice(a, "OpusTags");
    try comment.appendSlice(a, &.{ 3, 0, 0, 0 });
    try comment.appendSlice(a, "vnd");
    try comment.appendSlice(a, &.{ 1, 0, 0, 0 });
    const item = try std.fmt.allocPrint(a, "METADATA_BLOCK_PICTURE={s}", .{b64});
    var l: [4]u8 = undefined;
    std.mem.writeInt(u32, &l, @intCast(item.len), .little);
    try comment.appendSlice(a, &l);
    try comment.appendSlice(a, item);
    // Page 1: the head packet; page 2: the comment packet, split in 255-byte segments.
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(a, "OggS\x00\x02");
    try file.appendSlice(a, &std.mem.zeroes([20]u8));
    try file.append(a, 1); // one segment
    try file.append(a, 19);
    try file.appendSlice(a, "OpusHead\x01\x02\x00\x00\x80\xbb\x00\x00\x00\x00\x00");
    try file.appendSlice(a, "OggS\x00\x00");
    try file.appendSlice(a, &std.mem.zeroes([20]u8));
    const nseg = comment.items.len / 255 + 1;
    try std.testing.expect(nseg < 256);
    try file.append(a, @intCast(nseg));
    var left = comment.items.len;
    for (0..nseg) |_| {
        const s: usize = @min(left, 255);
        try file.append(a, @intCast(s));
        left -= s;
    }
    if (comment.items.len % 255 == 0) try file.append(a, 0);
    try file.appendSlice(a, comment.items);
    const c = (try find(a, file.items)).?;
    try std.testing.expectEqualStrings("OGGPIC", c.data);
}

test "deunsync" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const out = try deunsync(arena_state.allocator(), &.{ 1, 0xff, 0, 2, 0xff });
    try std.testing.expectEqualSlices(u8, &.{ 1, 0xff, 2, 0xff }, out);
}
