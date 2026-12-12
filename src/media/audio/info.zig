// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Audio file metadata read in pure Zig from the start (and, for Ogg, the end)
//! of a file: WAV, FLAC, MP3 (ID3v2 and the first frame) and Ogg Vorbis/Opus.
//! Nothing is decoded and every length read from the file is checked against
//! the bytes at hand. Knows nothing about terminals.

const std = @import("std");
const pipeline = @import("../../pipeline.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = @import("util_core").json;
const meta = @import("../meta.zig");

pub const Format = enum {
    wav,
    flac,
    mp3,
    ogg,

    pub fn name(f: Format) []const u8 {
        return @tagName(f);
    }
};

pub const Tags = struct {
    title: ?[]const u8 = null,
    artist: ?[]const u8 = null,
    album: ?[]const u8 = null,
    album_artist: ?[]const u8 = null,
    date: ?[]const u8 = null,
    track: ?[]const u8 = null,
    genre: ?[]const u8 = null,
    comment: ?[]const u8 = null,
};

pub const Info = struct {
    format: Format,
    codec: []const u8,
    sample_rate: ?u32 = null,
    channels: ?u32 = null,
    bits: ?u32 = null,
    /// Seconds.
    duration: ?f64 = null,
    /// True when the duration was worked out from the bit rate, not counted.
    duration_estimated: bool = false,
    /// Bits per second.
    bit_rate: ?u32 = null,
    lossless: bool = false,
    cover: bool = false,
    tags: Tags = .{},

    /// A copy whose strings belong to `arena` (the codec is a literal).
    pub fn keep(i: Info, arena: Allocator) Allocator.Error!Info {
        var copy = i;
        inline for ([_][]const u8{ "title", "artist", "album", "album_artist", "date", "track", "genre", "comment" }) |name| {
            if (@field(i.tags, name)) |text| @field(copy.tags, name) = try arena.dupe(u8, text);
        }
        return copy;
    }
};

/// Bits a second for `size` bytes over `seconds`; null when it cannot be said
/// (a crafted file can make the quotient larger than any number).
fn bitRate(size: u64, seconds: f64) ?u32 {
    const rate = @as(f64, @floatFromInt(size)) * 8 / seconds;
    if (!std.math.isFinite(rate) or rate < 0 or rate > std.math.maxInt(u32)) return null;
    return @intFromFloat(rate);
}

/// The first bytes of a file (at most a few hundred KiB), the last bytes of it
/// (may be empty) and its whole size. Returns null when the format is not
/// recognised. Strings in the result belong to `arena`.
pub fn read(arena: Allocator, head: []const u8, tail: []const u8, size: u64) Allocator.Error!?Info {
    return readParts(arena, .{ .head = head, .tail = tail, .size = size });
}

/// As `read`, with everything `readBytes` fetched.
pub fn readParts(arena: Allocator, parts: Bytes) Allocator.Error!?Info {
    const head = parts.head;
    const tail = parts.tail;
    const size = parts.size;
    if (head.len >= 12 and std.mem.eql(u8, head[0..4], "RIFF") and std.mem.eql(u8, head[8..12], "WAVE")) return try readWav(arena, head, size);
    if (head.len >= 4 and std.mem.eql(u8, head[0..4], "fLaC")) return try readFlac(arena, head, size);
    if (head.len >= 4 and std.mem.eql(u8, head[0..4], "OggS")) return try readOgg(arena, head, tail, size);
    return try readMp3(arena, head, tail, size, parts.after_tag);
}

pub const head_bytes = 256 * 1024;
pub const tail_bytes = 64 * 1024;

/// The start and the end of an open file, as `read` wants them.
pub const Bytes = struct {
    head: []const u8,
    tail: []const u8,
    size: u64,
    /// The first audio after an ID3v2 tag too long for `head` (cover art).
    after_tag: []const u8 = &.{},
};

/// Bytes from the end of a tag in which the first MPEG frame is looked for.
const frame_scan = 8192;

pub fn readBytes(arena: Allocator, io: Io, file: Io.File) error{ OutOfMemory, ReadFailed }!Bytes {
    const size = (file.stat(io) catch return error.ReadFailed).size;
    const head = try arena.alloc(u8, @intCast(@min(size, head_bytes)));
    const hn = file.readPositionalAll(io, head, 0) catch return error.ReadFailed;
    var tail: []const u8 = &.{};
    if (size <= head_bytes) {
        tail = head[hn -| tail_bytes..hn];
    } else {
        const tn: usize = @intCast(@min(size - head_bytes, tail_bytes));
        const t = try arena.alloc(u8, tn);
        const n = file.readPositionalAll(io, t, size - tn) catch 0;
        tail = t[0..n];
    }
    var head_used: []const u8 = head[0..hn];
    // A cover can push the tags past the head: read as far as they go.
    if (size > hn and hn >= 4) {
        if (std.mem.eql(u8, head[0..4], "OggS")) {
            head_used = try widerOgg(arena, io, file, size, head_used);
        } else if (std.mem.eql(u8, head[0..4], "fLaC")) {
            head_used = try widerFlac(arena, io, file, size, head_used);
        }
    }
    var after_tag: []const u8 = &.{};
    if (id3End(head[0..hn])) |end| if (end + frame_scan > hn and end < size) {
        // Room for a whole first frame and the start of the next.
        const buf = try arena.alloc(u8, @intCast(@min(size - end, 2 * frame_scan)));
        const n = file.readPositionalAll(io, buf, end) catch 0;
        after_tag = buf[0..n];
    };
    return .{ .head = head_used, .tail = tail, .size = size, .after_tag = after_tag };
}

/// The most that is read to find the tags of an Ogg or FLAC file.
const tags_limit = 16 << 20;

/// An Ogg file's start, long enough to hold its first two packets (the second
/// holds the tags and may carry a picture).
fn widerOgg(arena: Allocator, io: Io, file: Io.File, size: u64, head: []const u8) error{ OutOfMemory, ReadFailed }![]const u8 {
    var have = head;
    while (have.len < @min(size, tags_limit)) {
        if ((try oggPackets(arena, have)).done >= 2) break;
        const want: usize = @intCast(@min(size, @min(tags_limit, have.len * 4)));
        const buf = try arena.alloc(u8, want);
        const n = file.readPositionalAll(io, buf, 0) catch return error.ReadFailed;
        have = buf[0..n];
        if (n < want) break;
    }
    return have;
}

/// A FLAC file's start, long enough to hold the metadata blocks up to its
/// comments (a picture may come before them).
fn widerFlac(arena: Allocator, io: Io, file: Io.File, size: u64, head: []const u8) error{ OutOfMemory, ReadFailed }![]const u8 {
    // Walk the block headers; they are four bytes each.
    var o: u64 = 4;
    var end: u64 = 0;
    while (o + 4 <= size and o < tags_limit) {
        var h: [4]u8 = undefined;
        const got = file.readPositionalAll(io, &h, o) catch return error.ReadFailed;
        if (got < 4) break;
        const len = (@as(u64, h[1]) << 16) | (@as(u64, h[2]) << 8) | h[3];
        o += 4 + len;
        if (h[0] & 0x7F == 4 or h[0] & 0x80 != 0) {
            end = o;
            break;
        }
    }
    if (end <= head.len or end > tags_limit or end > size) return head;
    const buf = try arena.alloc(u8, @intCast(end));
    const n = file.readPositionalAll(io, buf, 0) catch return error.ReadFailed;
    return buf[0..n];
}

/// Read the start (and end) of an open file and interpret it. Null when the
/// format is not recognised.
pub fn readFile(arena: Allocator, io: Io, file: Io.File) error{ OutOfMemory, ReadFailed }!?Info {
    const b = try readBytes(arena, io, file);
    return readParts(arena, b);
}

pub const File = struct { path: []const u8, size: u64, info: Info };

const JsonTags = struct {
    title: ?[]const u8 = null,
    artist: ?[]const u8 = null,
    album: ?[]const u8 = null,
    album_artist: ?[]const u8 = null,
    date: ?[]const u8 = null,
    track: ?[]const u8 = null,
    genre: ?[]const u8 = null,
    comment: ?[]const u8 = null,
};
const JsonFile = struct {
    file: []const u8,
    format: []const u8,
    codec: []const u8 = "unknown",
    lossless: bool = false,
    sample_rate: ?u32 = null,
    channels: ?u32 = null,
    bits: ?u32 = null,
    duration: ?f64 = null,
    duration_estimated: bool = false,
    bit_rate: ?u32 = null,
    cover: bool = false,
    tags: JsonTags = .{},
    file_size: u64 = 0,
};

pub const ParseError = error{ InvalidJson, OutOfMemory };

/// Parse the array `writeJson` produces. Strings belong to `arena`.
pub fn parseJson(arena: Allocator, bytes: []const u8) ParseError![]File {
    const items = std.json.parseFromSliceLeaky([]JsonFile, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    const out = try arena.alloc(File, items.len);
    for (items, out) |j, *f| {
        const fmt = std.meta.stringToEnum(Format, j.format) orelse return error.InvalidJson;
        f.* = .{ .path = j.file, .size = j.file_size, .info = .{
            .format = fmt,
            .codec = j.codec,
            .sample_rate = j.sample_rate,
            .channels = j.channels,
            .bits = j.bits,
            .duration = j.duration,
            .duration_estimated = j.duration_estimated,
            .bit_rate = j.bit_rate,
            .lossless = j.lossless,
            .cover = j.cover,
            .tags = .{
                .title = j.tags.title,
                .artist = j.tags.artist,
                .album = j.tags.album,
                .album_artist = j.tags.album_artist,
                .date = j.tags.date,
                .track = j.tags.track,
                .genre = j.tags.genre,
                .comment = j.tags.comment,
            },
        } };
    }
    return out;
}

pub fn le16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
pub fn le32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
pub fn be32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .big);
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \x00\r\n\t");
}

/// A copy of `s` with control bytes (and bytes that make invalid UTF-8) kept
/// out, or null for an empty value.
fn clean(arena: Allocator, s: []const u8) Allocator.Error!?[]const u8 {
    const t = trimmed(s);
    if (t.len == 0) return null;
    const buf = try arena.alloc(u8, t.len);
    for (t, buf) |b, *o| o.* = if (b < 0x20 or b == 0x7f) ' ' else b;
    if (!std.unicode.utf8ValidateSlice(buf)) {
        // Treat as Latin-1.
        return try latin1(arena, t);
    }
    // C1 controls (U+0080..U+009F, C2 80..C2 9F) act on a terminal too.
    var i: usize = 0;
    while (i + 1 < buf.len) : (i += 1) {
        if (buf[i] == 0xc2 and buf[i + 1] >= 0x80 and buf[i + 1] <= 0x9f) @memset(buf[i..][0..2], ' ');
    }
    const out = trimmed(buf);
    return if (out.len == 0) null else out;
}

pub fn latin1(arena: Allocator, s: []const u8) Allocator.Error!?[]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (s) |b| {
        if (b < 0x20 or (b >= 0x7f and b < 0xa0)) {
            try list.append(arena, ' ');
        } else if (b < 0x80) {
            try list.append(arena, b);
        } else {
            try list.append(arena, 0xC0 | (b >> 6));
            try list.append(arena, 0x80 | (b & 0x3F));
        }
    }
    const t = trimmed(list.items);
    return if (t.len == 0) null else t;
}

pub fn utf16(arena: Allocator, s: []const u8, big: bool) Allocator.Error!?[]const u8 {
    var list: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i + 1 < s.len) : (i += 2) {
        var u: u21 = std.mem.readInt(u16, s[i..][0..2], if (big) .big else .little);
        if (u >= 0xD800 and u < 0xDC00 and i + 3 < s.len) {
            const lo = std.mem.readInt(u16, s[i + 2 ..][0..2], if (big) .big else .little);
            if (lo >= 0xDC00 and lo < 0xE000) {
                u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00);
                i += 2;
            }
        }
        if (u < 0x20 and u != 0) u = ' ';
        if (u == 0x7f or (u >= 0xD800 and u < 0xE000)) u = ' ';
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(u, &enc) catch continue;
        try list.appendSlice(arena, enc[0..n]);
    }
    const t = trimmed(list.items);
    return if (t.len == 0) null else t;
}

fn setIfEmpty(slot: *?[]const u8, v: ?[]const u8) void {
    if (slot.* == null) slot.* = v;
}

// ---------------------------------------------------------------- Vorbis comment

/// The comment block used by FLAC and Ogg (vendor string, then KEY=value).
fn parseVorbisComment(arena: Allocator, b: []const u8, tags: *Tags, cover: *bool) Allocator.Error!void {
    if (b.len < 8) return;
    const vlen = le32(b, 0);
    if (vlen > b.len - 4) return;
    var o: usize = 4 + vlen;
    if (o + 4 > b.len) return;
    var count = le32(b, o);
    o += 4;
    if (count > 4096) count = 4096;
    while (count > 0 and o + 4 <= b.len) : (count -= 1) {
        const n = le32(b, o);
        o += 4;
        if (n > b.len - o) return;
        const item = b[o..][0..n];
        o += n;
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        const key = item[0..eq];
        const val = item[eq + 1 ..];
        if (std.ascii.eqlIgnoreCase(key, "title")) setIfEmpty(&tags.title, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "artist")) setIfEmpty(&tags.artist, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "album")) setIfEmpty(&tags.album, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "albumartist")) setIfEmpty(&tags.album_artist, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "date")) setIfEmpty(&tags.date, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "tracknumber")) setIfEmpty(&tags.track, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "genre")) setIfEmpty(&tags.genre, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "comment") or std.ascii.eqlIgnoreCase(key, "description")) setIfEmpty(&tags.comment, try clean(arena, val))
        else if (std.ascii.eqlIgnoreCase(key, "metadata_block_picture")) cover.* = true;
    }
}

// ---------------------------------------------------------------- WAV

fn wavCodec(tag: u16, ext: ?u16) struct { name: []const u8, lossless: bool } {
    const t = if (tag == 0xFFFE) (ext orelse tag) else tag;
    return switch (t) {
        1 => .{ .name = "pcm", .lossless = true },
        3 => .{ .name = "pcm_float", .lossless = true },
        6 => .{ .name = "alaw", .lossless = false },
        7 => .{ .name = "mulaw", .lossless = false },
        0x11 => .{ .name = "adpcm_ima", .lossless = false },
        2 => .{ .name = "adpcm_ms", .lossless = false },
        0x55 => .{ .name = "mp3", .lossless = false },
        else => .{ .name = "unknown", .lossless = false },
    };
}

fn readWav(arena: Allocator, b: []const u8, size: u64) Allocator.Error!?Info {
    var info: Info = .{ .format = .wav, .codec = "unknown" };
    var byte_rate: u32 = 0;
    var data_len: ?u64 = null;
    var have_fmt = false;
    var o: usize = 12;
    while (o + 8 <= b.len) {
        const id = b[o..][0..4];
        const len: u64 = le32(b, o + 4);
        const body = o + 8;
        if (std.mem.eql(u8, id, "fmt ")) {
            if (len < 16 or body + 16 > b.len) return null;
            const tag = le16(b, body);
            const ext: ?u16 = if (tag == 0xFFFE and len >= 26 and body + 26 <= b.len) le16(b, body + 24) else null;
            const c = wavCodec(tag, ext);
            info.codec = c.name;
            info.lossless = c.lossless;
            info.channels = le16(b, body + 2);
            info.sample_rate = le32(b, body + 4);
            byte_rate = le32(b, body + 8);
            info.bits = le16(b, body + 14);
            if (info.bits.? == 0) info.bits = null;
            have_fmt = true;
        } else if (std.mem.eql(u8, id, "data")) {
            const avail = size -| body;
            data_len = if (len == 0xFFFFFFFF or len > avail) avail else len;
            // The chunks after the audio are usually out of reach; metadata
            // that comes first has been read.
            if (body + len > b.len) break;
        } else if (std.mem.eql(u8, id, "LIST") and len >= 4 and body + 4 <= b.len and std.mem.eql(u8, b[body..][0..4], "INFO")) {
            const end = @min(b.len, body + len);
            var p = body + 4;
            while (p + 8 <= end) {
                const sid = b[p..][0..4];
                const slen = le32(b, p + 4);
                const sb = p + 8;
                if (slen > end - sb) break;
                const val = try clean(arena, b[sb..][0..slen]);
                if (std.mem.eql(u8, sid, "INAM")) setIfEmpty(&info.tags.title, val)
                else if (std.mem.eql(u8, sid, "IART")) setIfEmpty(&info.tags.artist, val)
                else if (std.mem.eql(u8, sid, "IPRD")) setIfEmpty(&info.tags.album, val)
                else if (std.mem.eql(u8, sid, "ICRD")) setIfEmpty(&info.tags.date, val)
                else if (std.mem.eql(u8, sid, "IGNR")) setIfEmpty(&info.tags.genre, val)
                else if (std.mem.eql(u8, sid, "ITRK")) setIfEmpty(&info.tags.track, val)
                else if (std.mem.eql(u8, sid, "ICMT")) setIfEmpty(&info.tags.comment, val);
                p = sb + slen + (slen & 1);
            }
        }
        const next = body + len + (len & 1);
        if (next > b.len) break;
        o = @intCast(next);
    }
    if (!have_fmt) return null;
    if (data_len) |d| if (byte_rate > 0) {
        info.duration = @as(f64, @floatFromInt(d)) / @as(f64, @floatFromInt(byte_rate));
        info.bit_rate = std.math.cast(u32, @as(u64, byte_rate) * 8);
    };
    return info;
}

// ---------------------------------------------------------------- FLAC

fn readFlac(arena: Allocator, b: []const u8, size: u64) Allocator.Error!?Info {
    var info: Info = .{ .format = .flac, .codec = "flac", .lossless = true };
    var o: usize = 4;
    var got_streaminfo = false;
    while (o + 4 <= b.len) {
        const hdr = b[o];
        const last = hdr & 0x80 != 0;
        const kind = hdr & 0x7F;
        const len = (@as(usize, b[o + 1]) << 16) | (@as(usize, b[o + 2]) << 8) | b[o + 3];
        const body = o + 4;
        const have = @min(len, b.len - body);
        const blk = b[body..][0..have];
        if (kind == 0 and have >= 18) {
            const rate = (@as(u32, blk[10]) << 12) | (@as(u32, blk[11]) << 4) | (blk[12] >> 4);
            info.sample_rate = if (rate == 0) null else rate;
            info.channels = ((blk[12] >> 1) & 7) + 1;
            info.bits = ((@as(u32, blk[12] & 1) << 4) | (blk[13] >> 4)) + 1;
            const total = (@as(u64, blk[13] & 0xF) << 32) | (@as(u64, blk[14]) << 24) | (@as(u64, blk[15]) << 16) | (@as(u64, blk[16]) << 8) | blk[17];
            if (total > 0 and rate > 0) info.duration = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(rate));
            got_streaminfo = true;
        } else if (kind == 4 and have == len) {
            try parseVorbisComment(arena, blk, &info.tags, &info.cover);
        } else if (kind == 6) {
            info.cover = true;
        }
        if (last or body + len > b.len) break;
        o = body + len;
    }
    if (!got_streaminfo) return null;
    if (info.duration) |d| if (d > 0) {
        info.bit_rate = bitRate(size, d);
    };
    return info;
}

// ---------------------------------------------------------------- MP3

const bitrates_v1_l3 = [_]u16{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0 };
const bitrates_v1_l2 = [_]u16{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0 };
const bitrates_v1_l1 = [_]u16{ 0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0 };
const bitrates_v2_l1 = [_]u16{ 0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0 };
const bitrates_v2_l23 = [_]u16{ 0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0 };

pub fn syncsafe(b: []const u8) u32 {
    return (@as(u32, b[0] & 0x7F) << 21) | (@as(u32, b[1] & 0x7F) << 14) | (@as(u32, b[2] & 0x7F) << 7) | (b[3] & 0x7F);
}

pub fn id3Text(arena: Allocator, body: []const u8) Allocator.Error!?[]const u8 {
    if (body.len < 1) return null;
    const enc = body[0];
    const text = body[1..];
    return switch (enc) {
        0 => try latin1(arena, text),
        1 => blk: {
            if (text.len >= 2 and text[0] == 0xFE and text[1] == 0xFF) break :blk try utf16(arena, text[2..], true);
            if (text.len >= 2 and text[0] == 0xFF and text[1] == 0xFE) break :blk try utf16(arena, text[2..], false);
            break :blk try utf16(arena, text, false);
        },
        2 => try utf16(arena, text, true),
        else => try clean(arena, text),
    };
}

/// The offset just past the ID3v2 tag that `b` starts with, from its header.
fn id3End(b: []const u8) ?u64 {
    if (b.len < 10 or !std.mem.eql(u8, b[0..3], "ID3") or b[3] < 2 or b[3] > 4) return null;
    return 10 + @as(u64, syncsafe(b[6..10]));
}

/// Walk the ID3v2 tag; returns the offset of the first byte after it.
fn readId3(arena: Allocator, b: []const u8, tags: *Tags, cover: *bool) Allocator.Error!usize {
    if (b.len < 10 or !std.mem.eql(u8, b[0..3], "ID3")) return 0;
    const ver = b[3];
    if (ver < 2 or ver > 4) return 0;
    const flags = b[5];
    const tag_len: usize = syncsafe(b[6..10]);
    const end = 10 + tag_len;
    var o: usize = 10;
    if (flags & 0x40 != 0 and ver >= 3 and o + 4 <= b.len) {
        o += if (ver == 4) syncsafe(b[o..][0..4]) else 4 + @as(usize, be32(b, o));
    }
    const limit = @min(end, b.len);
    const idlen: usize = if (ver == 2) 3 else 4;
    const hlen: usize = if (ver == 2) 6 else 10;
    while (o + hlen <= limit) {
        if (b[o] == 0) break;
        const id = b[o..][0..idlen];
        const flen: usize = switch (ver) {
            2 => (@as(usize, b[o + 3]) << 16) | (@as(usize, b[o + 4]) << 8) | b[o + 5],
            3 => be32(b, o + 4),
            else => syncsafe(b[o + 4 ..][0..4]),
        };
        const body = o + hlen;
        if (flen > limit - body) break;
        const fb = b[body..][0..flen];
        const eql = std.mem.eql;
        if (eql(u8, id, "TIT2") or eql(u8, id, "TT2")) setIfEmpty(&tags.title, try id3Text(arena, fb))
        else if (eql(u8, id, "TPE1") or eql(u8, id, "TP1")) setIfEmpty(&tags.artist, try id3Text(arena, fb))
        else if (eql(u8, id, "TALB") or eql(u8, id, "TAL")) setIfEmpty(&tags.album, try id3Text(arena, fb))
        else if (eql(u8, id, "TPE2") or eql(u8, id, "TP2")) setIfEmpty(&tags.album_artist, try id3Text(arena, fb))
        else if (eql(u8, id, "TDRC") or eql(u8, id, "TYER") or eql(u8, id, "TYE")) setIfEmpty(&tags.date, try id3Text(arena, fb))
        else if (eql(u8, id, "TRCK") or eql(u8, id, "TRK")) setIfEmpty(&tags.track, try id3Text(arena, fb))
        else if (eql(u8, id, "TCON") or eql(u8, id, "TCO")) setIfEmpty(&tags.genre, try id3Text(arena, fb))
        else if (eql(u8, id, "APIC") or eql(u8, id, "PIC")) cover.* = true;
        o = body + flen;
    }
    return end;
}

/// An MPEG audio frame header at `b[o..]`: its length and bit rate; null where
/// there is none.
fn frameAt(b: []const u8, o: usize) ?struct { len: u32, kbps: u32 } {
    if (o + 4 > b.len or b[o] != 0xFF or b[o + 1] & 0xE0 != 0xE0) return null;
    const ver_bits = (b[o + 1] >> 3) & 3;
    const layer_bits = (b[o + 1] >> 1) & 3;
    const br_idx = b[o + 2] >> 4;
    const sr_idx = (b[o + 2] >> 2) & 3;
    if (ver_bits == 1 or layer_bits == 0 or br_idx == 0 or br_idx == 15 or sr_idx == 3) return null;
    const v1 = ver_bits == 3;
    const rates = [_]u32{ 44100, 48000, 32000 };
    var rate = rates[sr_idx];
    if (ver_bits == 2) rate /= 2;
    if (ver_bits == 0) rate /= 4;
    const kbps: u32 = switch (layer_bits) {
        3 => if (v1) bitrates_v1_l1[br_idx] else bitrates_v2_l1[br_idx],
        2 => if (v1) bitrates_v1_l2[br_idx] else bitrates_v2_l23[br_idx],
        else => if (v1) bitrates_v1_l3[br_idx] else bitrates_v2_l23[br_idx],
    };
    const pad: u32 = (b[o + 2] >> 1) & 1;
    const len: u32 = switch (layer_bits) {
        3 => (12 * kbps * 1000 / rate + pad) * 4,
        2 => 144 * kbps * 1000 / rate + pad,
        else => (if (v1) @as(u32, 144) else 72) * kbps * 1000 / rate + pad,
    };
    if (len < 8) return null;
    return .{ .len = len, .kbps = kbps };
}

/// The mean bit rate over the chain of frames that starts at `b[o..]`, by the
/// number of frames (what a variable bit rate file needs: the first frame says
/// little). Null when not even two frames follow one another.
fn chainRate(b: []const u8, start: usize) ?f64 {
    var o = start;
    var sum: u64 = 0;
    var n: u32 = 0;
    while (n < 4000) {
        const f = frameAt(b, o) orelse break;
        sum += f.kbps;
        n += 1;
        o += f.len;
    }
    if (n < 2) return null;
    return @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n));
}

/// A frame in `b` that three others follow, from the end of the buffer's
/// first quarter on (the tail of a file may begin in the middle of a frame).
fn chainStart(b: []const u8) ?usize {
    var o: usize = 0;
    while (o + 4 <= b.len and o < 4096) : (o += 1) {
        const f1 = frameAt(b, o) orelse continue;
        const f2 = frameAt(b, o + f1.len) orelse continue;
        _ = frameAt(b, o + f1.len + f2.len) orelse continue;
        return o;
    }
    return null;
}

fn readMp3(arena: Allocator, head: []const u8, tail: []const u8, size: u64, after_tag: []const u8) Allocator.Error!?Info {
    var info: Info = .{ .format = .mp3, .codec = "mp3" };
    const tag_end = try readId3(arena, head, &info.tags, &info.cover);
    // Find the first plausible frame header after the tag, in `head` or in
    // what was read from the tag's end; `base` is where `b` lies in the file.
    const far = after_tag.len > 0;
    const b = if (far) after_tag else head;
    const base: u64 = if (far) tag_end else 0;
    var o: usize = if (far) 0 else tag_end;
    const scan_end = @min(b.len, o +| frame_scan);
    while (o + 4 <= scan_end) : (o += 1) {
        if (b[o] != 0xFF or b[o + 1] & 0xE0 != 0xE0) continue;
        const ver_bits = (b[o + 1] >> 3) & 3;
        const layer_bits = (b[o + 1] >> 1) & 3;
        const br_idx = b[o + 2] >> 4;
        const sr_idx = (b[o + 2] >> 2) & 3;
        if (ver_bits == 1 or layer_bits == 0 or br_idx == 0 or br_idx == 15 or sr_idx == 3) continue;
        const v1 = ver_bits == 3;
        const rates = [_]u32{ 44100, 48000, 32000 };
        var rate = rates[sr_idx];
        if (ver_bits == 2) rate /= 2;
        if (ver_bits == 0) rate /= 4;
        const kbps: u32 = switch (layer_bits) {
            3 => if (v1) bitrates_v1_l1[br_idx] else bitrates_v2_l1[br_idx],
            2 => if (v1) bitrates_v1_l2[br_idx] else bitrates_v2_l23[br_idx],
            else => if (v1) bitrates_v1_l3[br_idx] else bitrates_v2_l23[br_idx],
        };
        const pad: u32 = (b[o + 2] >> 1) & 1;
        const flen: u32 = switch (layer_bits) {
            3 => (12 * kbps * 1000 / rate + pad) * 4,
            2 => 144 * kbps * 1000 / rate + pad,
            else => (if (v1) @as(u32, 144) else 72) * kbps * 1000 / rate + pad,
        };
        // A real frame is followed by another one; this keeps stray bytes
        // in other kinds of file from being taken for audio.
        if (o + flen + 2 > b.len) continue;
        if (b[o + flen] != 0xFF or b[o + flen + 1] & 0xE0 != 0xE0) continue;
        const mono = (b[o + 3] >> 6) == 3;
        const spf: u32 = switch (layer_bits) {
            3 => 384,
            2 => 1152,
            else => if (v1) 1152 else 576,
        };
        info.sample_rate = rate;
        info.channels = if (mono) 1 else 2;
        info.codec = switch (layer_bits) {
            3 => "mp1",
            2 => "mp2",
            else => "mp3",
        };
        // A Xing or Info header in the first frame counts the frames (VBR).
        const side: usize = if (v1) (if (mono) 17 else 32) else (if (mono) 9 else 17);
        const x = o + 4 + side;
        if (x + 12 <= b.len and (std.mem.eql(u8, b[x..][0..4], "Xing") or std.mem.eql(u8, b[x..][0..4], "Info")) and be32(b, x + 4) & 1 != 0) {
            const frames = be32(b, x + 8);
            if (frames > 0) {
                const d = @as(f64, @floatFromInt(frames)) * @as(f64, @floatFromInt(spf)) / @as(f64, @floatFromInt(rate));
                info.duration = d;
                info.bit_rate = bitRate(size -| (base + o), d);
                return info;
            }
        }
        // Frames of differing rates mean variable bit rate without a count: the
        // mean over what is at the start and what is at the end stands for it.
        var mean: f64 = @floatFromInt(kbps);
        if (chainRate(b, o)) |from_start| {
            mean = from_start;
            if (size > head.len + tail.len) if (chainStart(tail)) |t| if (chainRate(tail, t)) |from_end| {
                mean = (from_start + from_end) / 2;
            };
        }
        info.bit_rate = @intFromFloat(mean * 1000);
        if (mean > 0 and size > base + o) {
            info.duration = @as(f64, @floatFromInt(size - (base + o))) * 8 / (mean * 1000);
            info.duration_estimated = true;
        }
        return info;
    }
    // A tag that runs past what was read still says what the file is.
    if (tag_end > head.len and tag_end < size) return info;
    return null;
}

// ---------------------------------------------------------------- Ogg

pub const Packets = struct {
    data: [2]std.ArrayList(u8) = .{ .empty, .empty },
    done: usize = 0,
};

/// The first two packets of a logical stream, from pages that start `b`.
pub fn oggPackets(arena: Allocator, b: []const u8) Allocator.Error!Packets {
    var pk: Packets = .{};
    var o: usize = 0;
    while (pk.done < 2 and o + 27 <= b.len and std.mem.eql(u8, b[o..][0..4], "OggS")) {
        const nseg: usize = b[o + 26];
        if (o + 27 + nseg > b.len) break;
        const table = b[o + 27 ..][0..nseg];
        var p = o + 27 + nseg;
        for (table) |seg| {
            if (p + seg > b.len) return pk;
            if (pk.done < 2) {
                if (pk.data[pk.done].items.len + seg > 16 << 20) return pk;
                try pk.data[pk.done].appendSlice(arena, b[p..][0..seg]);
            }
            p += seg;
            if (seg < 255) {
                pk.done += 1;
                if (pk.done >= 2) break;
            }
        }
        o = p;
    }
    return pk;
}

fn readOgg(arena: Allocator, head: []const u8, tail: []const u8, size: u64) Allocator.Error!?Info {
    const pk = try oggPackets(arena, head);
    const first = pk.data[0].items;
    var info: Info = .{ .format = .ogg, .codec = "unknown" };
    var cover = false;
    var opus_skip: u32 = 0;
    var granule_rate: u32 = 0;
    if (first.len >= 30 and std.mem.eql(u8, first[0..7], "\x01vorbis")) {
        info.codec = "vorbis";
        info.channels = first[11];
        info.sample_rate = le32(first, 12);
        const nominal = std.mem.readInt(i32, first[20..][0..4], .little);
        if (nominal > 0) info.bit_rate = @intCast(nominal);
        granule_rate = info.sample_rate.?;
        if (pk.done >= 2 and pk.data[1].items.len > 7 and std.mem.eql(u8, pk.data[1].items[0..7], "\x03vorbis"))
            try parseVorbisComment(arena, pk.data[1].items[7..], &info.tags, &cover);
    } else if (first.len >= 19 and std.mem.eql(u8, first[0..8], "OpusHead")) {
        info.codec = "opus";
        info.channels = first[9];
        opus_skip = le16(first, 10);
        info.sample_rate = le32(first, 12);
        granule_rate = 48000;
        if (pk.done >= 2 and pk.data[1].items.len > 8 and std.mem.eql(u8, pk.data[1].items[0..8], "OpusTags"))
            try parseVorbisComment(arena, pk.data[1].items[8..], &info.tags, &cover);
    } else return null;
    info.cover = cover;
    if (info.sample_rate) |r| if (r == 0) {
        info.sample_rate = null;
    };
    // The last page's granule position counts the samples.
    var i: usize = tail.len;
    while (i > 0) {
        i -= 1;
        if (i + 14 <= tail.len and std.mem.eql(u8, tail[i..][0..4], "OggS")) {
            const g = std.mem.readInt(i64, tail[i + 6 ..][0..8], .little);
            if (g > 0 and granule_rate > 0) {
                const samples: u64 = @as(u64, @intCast(g)) -| opus_skip;
                const d = @as(f64, @floatFromInt(samples)) / @as(f64, @floatFromInt(granule_rate));
                if (d > 0) {
                    info.duration = d;
                    info.bit_rate = bitRate(size, d);
                }
            }
            break;
        }
    }
    return info;
}

// ---------------------------------------------------------------- output

fn optU32(w: *Io.Writer, v: ?u32) Io.Writer.Error!void {
    if (v) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
}

const writeSafe = @import("../document/text.zig").writeSafe;

pub fn writeJson(w: *Io.Writer, path: []const u8, size: u64, i: Info) Io.Writer.Error!void {
    return writeJsonWith(w, path, size, i, null);
}

/// As `writeJson`, with every metadata entry under "metadata" when given.
pub fn writeJsonWith(w: *Io.Writer, path: []const u8, size: u64, i: Info, entries: ?[]const meta.Entry) Io.Writer.Error!void {
    try w.writeAll("{\"file\":");
    try json.writeString(w, path);
    try w.writeByte(',');
    try pipeline.writePath(w, path);
    try w.print(",\"format\":\"{s}\",\"codec\":\"{s}\",\"lossless\":{s},\"sample_rate\":", .{ i.format.name(), i.codec, if (i.lossless) "true" else "false" });
    try optU32(w, i.sample_rate);
    try w.writeAll(",\"channels\":");
    try optU32(w, i.channels);
    try w.writeAll(",\"bits\":");
    try optU32(w, i.bits);
    try w.writeAll(",\"duration\":");
    if (i.duration) |d| try w.print("{d:.3}", .{d}) else try w.writeAll("null");
    try w.print(",\"duration_estimated\":{s},\"bit_rate\":", .{if (i.duration_estimated) "true" else "false"});
    try optU32(w, i.bit_rate);
    try w.print(",\"cover\":{s},\"tags\":{{", .{if (i.cover) "true" else "false"});
    const names = [_][]const u8{ "title", "artist", "album", "album_artist", "date", "track", "genre", "comment" };
    inline for (names, 0..) |n, k| {
        if (k > 0) try w.writeByte(',');
        try w.print("\"{s}\":", .{n});
        try json.writeOptString(w, @field(i.tags, n));
    }
    try w.writeByte('}');
    if (entries) |m| {
        try w.writeAll(",\"metadata\":");
        try meta.writeJson(w, m);
    }
    try w.print(",\"file_size\":{d}}}", .{size});
}

pub fn writeText(w: *Io.Writer, path: []const u8, size: u64, i: Info) Io.Writer.Error!void {
    return writeTextWith(w, path, size, i, null);
}

pub fn writeTextWith(w: *Io.Writer, path: []const u8, size: u64, i: Info, entries: ?[]const meta.Entry) Io.Writer.Error!void {
    try w.writeAll("file:        ");
    try writeSafe(w, path);
    try w.print("\nformat:      {s}\ncodec:       {s}{s}\n", .{ i.format.name(), i.codec, if (i.lossless) " (lossless)" else "" });
    if (i.duration) |d| {
        const total: u64 = @intFromFloat(std.math.clamp(d, 0, 1e15));
        try w.print("duration:    {d}:{d:0>2}:{d:0>2}.{d:0>3}{s}\n", .{ total / 3600, total / 60 % 60, total % 60, @as(u64, @intFromFloat((d - @floor(d)) * 1000)), if (i.duration_estimated) " (estimated)" else "" });
    }
    if (i.sample_rate) |r| try w.print("sample rate: {d} Hz\n", .{r});
    if (i.channels) |c| try w.print("channels:    {d}\n", .{c});
    if (i.bits) |b| try w.print("bits/sample: {d}\n", .{b});
    if (i.bit_rate) |b| try w.print("bit rate:    {d} kbit/s\n", .{(b + 500) / 1000});
    const t = i.tags;
    const fields = [_]struct { []const u8, ?[]const u8 }{
        .{ "title", t.title },     .{ "artist", t.artist }, .{ "album", t.album }, .{ "album artist", t.album_artist },
        .{ "date", t.date },       .{ "track", t.track },   .{ "genre", t.genre }, .{ "comment", t.comment },
    };
    for (fields) |f| if (f[1]) |v| {
        try w.print("{s}:", .{f[0]});
        try w.splatByteAll(' ', 13 -| (f[0].len + 1));
        try writeSafe(w, v);
        try w.writeByte('\n');
    };
    if (i.cover) try w.writeAll("cover art:   yes\n");
    try w.print("file size:   {d} bytes\n", .{size});
    if (entries) |m| {
        try w.print("metadata:    {d} entries\n", .{m.len});
        try meta.writeText(w, m, "  ");
    }
}

// ---------------------------------------------------------------- tests

fn le(comptime T: type, v: T) [@sizeOf(T)]u8 {
    var out: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &out, v, .little);
    return out;
}

test "wav: format, duration and INFO tags" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "RIFF\x00\x00\x00\x00WAVEfmt ");
    try b.appendSlice(a, &le(u32, 16));
    try b.appendSlice(a, &le(u16, 1));
    try b.appendSlice(a, &le(u16, 2));
    try b.appendSlice(a, &le(u32, 44100));
    try b.appendSlice(a, &le(u32, 176400));
    try b.appendSlice(a, &le(u16, 4));
    try b.appendSlice(a, &le(u16, 16));
    try b.appendSlice(a, "LIST");
    try b.appendSlice(a, &le(u32, 4 + 8 + 4));
    try b.appendSlice(a, "INFOINAM");
    try b.appendSlice(a, &le(u32, 4));
    try b.appendSlice(a, "Hi\x1b\x00");
    try b.appendSlice(a, "data");
    try b.appendSlice(a, &le(u32, 176400 * 3));
    const info = (try read(a, b.items, &.{}, b.items.len + 176400 * 3)).?;
    try t.expectEqual(Format.wav, info.format);
    try t.expectEqualStrings("pcm", info.codec);
    try t.expectEqual(@as(?u32, 44100), info.sample_rate);
    try t.expectEqual(@as(?u32, 2), info.channels);
    try t.expectEqual(@as(?u32, 16), info.bits);
    try t.expectApproxEqAbs(@as(f64, 3), info.duration.?, 0.001);
    try t.expectEqualStrings("Hi", info.tags.title.?);
    try t.expect(info.lossless);
}

test "flac: streaminfo and vorbis comment" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "fLaC");
    // STREAMINFO: 44100 Hz, 2 channels, 16 bits, 441000 samples.
    var si: [34]u8 = @splat(0);
    const rate: u32 = 44100;
    si[10] = @intCast(rate >> 12);
    si[11] = @intCast((rate >> 4) & 0xFF);
    si[12] = @intCast(((rate & 0xF) << 4) | (1 << 1) | ((16 - 1) >> 4));
    si[13] = @intCast((((16 - 1) & 0xF) << 4) | ((441000 >> 32) & 0xF));
    std.mem.writeInt(u32, si[14..18], 441000, .big);
    try b.appendSlice(a, &.{ 0x00, 0, 0, 34 });
    try b.appendSlice(a, &si);
    const vc = "\x04\x00\x00\x00abcd\x01\x00\x00\x00\x0e\x00\x00\x00TITLE=Song One";
    try b.appendSlice(a, &.{ 0x84, 0, 0, vc.len });
    try b.appendSlice(a, vc);
    const info = (try read(a, b.items, &.{}, 100000)).?;
    try t.expectEqual(Format.flac, info.format);
    try t.expectEqual(@as(?u32, 44100), info.sample_rate);
    try t.expectEqual(@as(?u32, 2), info.channels);
    try t.expectEqual(@as(?u32, 16), info.bits);
    try t.expectApproxEqAbs(@as(f64, 10), info.duration.?, 0.001);
    try t.expectEqualStrings("Song One", info.tags.title.?);
}

test "mp3: ID3v2.3 text frames, Latin-1 and UTF-16, and a CBR frame header" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var frames: std.ArrayList(u8) = .empty;
    try frames.appendSlice(a, "TIT2");
    try frames.appendSlice(a, &.{ 0, 0, 0, 5, 0, 0, 0 });
    try frames.appendSlice(a, "Caf\xe9");
    try frames.appendSlice(a, "TPE1");
    try frames.appendSlice(a, &.{ 0, 0, 0, 7, 0, 0, 1, 0xFF, 0xFE, 'A', 0, 'B', 0 });
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a, "ID3\x03\x00\x00");
    const n = frames.items.len;
    try b.appendSlice(a, &.{ @intCast((n >> 21) & 0x7F), @intCast((n >> 14) & 0x7F), @intCast((n >> 7) & 0x7F), @intCast(n & 0x7F) });
    try b.appendSlice(a, frames.items);
    const audio_start = b.items.len;
    // MPEG1 Layer III, 128 kbit/s, 44100 Hz, stereo.
    try b.appendSlice(a, &.{ 0xFF, 0xFB, 0x90, 0x00 });
    try b.appendNTimes(a, 0, 413);
    try b.appendSlice(a, &.{ 0xFF, 0xFB, 0x90, 0x00 });
    const info = (try read(a, b.items, &.{}, audio_start + 16000)).?;
    try t.expectEqual(Format.mp3, info.format);
    try t.expectEqualStrings("Café", info.tags.title.?);
    try t.expectEqualStrings("AB", info.tags.artist.?);
    try t.expectEqual(@as(?u32, 44100), info.sample_rate);
    try t.expectEqual(@as(?u32, 128000), info.bit_rate);
    try t.expect(info.duration_estimated);
    try t.expectApproxEqAbs(@as(f64, 1), info.duration.?, 0.001);
}

test "ogg opus: head, tags and duration from the last page" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var b: std.ArrayList(u8) = .empty;
    const head = "OpusHead\x01\x02\x38\x01\x80\xbb\x00\x00\x00\x00\x00";
    const tags = "OpusTags\x04\x00\x00\x00abcd\x01\x00\x00\x00\x0c\x00\x00\x00ARTIST=Band!";
    for ([_][]const u8{ head, tags }) |pkt| {
        try b.appendSlice(a, "OggS\x00\x00");
        try b.appendNTimes(a, 0, 8 + 4 + 4 + 4);
        try b.append(a, 1);
        try b.append(a, @intCast(pkt.len));
        try b.appendSlice(a, pkt);
    }
    var last: std.ArrayList(u8) = .empty;
    try last.appendSlice(a, "OggS\x00\x04");
    try last.appendSlice(a, &le(i64, 48000 * 5 + 312));
    const info = (try read(a, b.items, last.items, 480000)).?;
    try t.expectEqualStrings("opus", info.codec);
    try t.expectEqual(@as(?u32, 2), info.channels);
    try t.expectEqualStrings("Band!", info.tags.artist.?);
    try t.expectApproxEqAbs(@as(f64, 5), info.duration.?, 0.001);
}

test "unrecognised and truncated input gives null, never a crash" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try t.expect((try read(a, "", &.{}, 0)) == null);
    try t.expect((try read(a, "hello world, not audio", &.{}, 22)) == null);
    try t.expect((try read(a, "RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00", &.{}, 20)) == null);
    try t.expect((try read(a, "fLaC\x00\x00\x00\x22", &.{}, 20)) == null);
    try t.expect((try read(a, "OggS\x00\x02", &.{}, 6)) == null);
    // Every prefix of a valid WAV header is handled.
    const wav = "RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x44\xac\x00\x00\x88\x58\x01\x00\x02\x00\x10\x00data\x00\x00\x00\x00";
    for (0..wav.len) |n| _ = try read(a, wav[0..n], &.{}, n);
}

test "parseJson reads what writeJson wrote" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [2048]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte('[');
    try writeJson(&w, "a \"b\".mp3", 99, .{ .format = .mp3, .codec = "mp3", .sample_rate = 44100, .duration = 12.5, .tags = .{ .artist = "X" } });
    try w.writeByte(']');
    const files = try parseJson(a, w.buffered());
    try t.expectEqual(@as(usize, 1), files.len);
    try t.expectEqualStrings("a \"b\".mp3", files[0].path);
    try t.expectEqual(@as(u64, 99), files[0].size);
    try t.expectEqualStrings("X", files[0].info.tags.artist.?);
    try t.expectError(error.InvalidJson, parseJson(a, "[{\"file\":\"x\",\"format\":\"aiff\"}]"));
    try t.expectError(error.InvalidJson, parseJson(a, "nope"));
}

test "parseJson keeps every field: what is read is written again the same" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const original: Info = .{
        .format = .flac,
        .codec = "flac",
        .sample_rate = 96000,
        .channels = 6,
        .bits = 24,
        .duration = 183.25,
        .duration_estimated = true,
        .bit_rate = 1411000,
        .lossless = true,
        .cover = true,
        .tags = .{ .title = "T", .artist = "Ar", .album = "Al", .album_artist = "AA", .date = "2024", .track = "3/9", .genre = "G", .comment = "C \"q\"" },
    };
    var first: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&first);
    try w.writeByte('[');
    try writeJson(&w, "x.flac", 7, original);
    try w.writeByte(']');
    const files = try parseJson(a, w.buffered());
    try t.expectEqual(@as(usize, 1), files.len);
    const got = files[0].info;
    try t.expectEqual(original.format, got.format);
    try t.expectEqualStrings(original.codec, got.codec);
    try t.expectEqual(original.sample_rate, got.sample_rate);
    try t.expectEqual(original.channels, got.channels);
    try t.expectEqual(original.bits, got.bits);
    try t.expectEqual(original.duration, got.duration);
    try t.expectEqual(original.duration_estimated, got.duration_estimated);
    try t.expectEqual(original.bit_rate, got.bit_rate);
    try t.expectEqual(original.lossless, got.lossless);
    try t.expectEqual(original.cover, got.cover);
    inline for ([_][]const u8{ "title", "artist", "album", "album_artist", "date", "track", "genre", "comment" }) |name| {
        try t.expectEqualStrings(@field(original.tags, name).?, @field(got.tags, name) orelse "(missing)");
    }
    var second: [4096]u8 = undefined;
    var w2 = Io.Writer.fixed(&second);
    try w2.writeByte('[');
    try writeJson(&w2, files[0].path, files[0].size, got);
    try w2.writeByte(']');
    try t.expectEqualStrings(w.buffered(), w2.buffered());
}

test "text output hides control bytes" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeText(&w, "a\x1b[2Jb\x07.flac", 5, .{ .format = .flac, .codec = "flac", .tags = .{ .title = "x\u{9b}1m" } });
    try t.expect(std.mem.indexOf(u8, w.buffered(), "a?[2Jb?.flac") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "x?1m") != null);
    for ([_][]const u8{ "\x1b", "\x07", "\u{9b}" }) |bad| try t.expect(std.mem.indexOf(u8, w.buffered(), bad) == null);
}

test "text output and tags neutralise C1 controls and bad bytes" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeSafe(&w, "a\u{9b}2J\x9b.flac");
    try t.expectEqualStrings("a?2J?.flac", w.buffered());
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("T  x", (try clean(arena.allocator(), "T\u{9b}x")).?);
    try t.expectEqualStrings("T x", (try clean(arena.allocator(), "T\x9bx")).?);
}

test "an MP3 whose cover is longer than the head is still read" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    // ID3v2.3: a title, then padding standing for a picture; then two frames
    // of MPEG-1 layer III, 128 kbit/s, 44.1 kHz.
    const tag_len = head_bytes + 1000;
    const data = try arena.allocator().alloc(u8, 10 + tag_len + 2 * 417 + 4);
    @memset(data, 0);
    const header = "ID3\x03\x00\x00" ++ [_]u8{ (tag_len >> 21) & 0x7f, (tag_len >> 14) & 0x7f, (tag_len >> 7) & 0x7f, tag_len & 0x7f } ++ "TIT2\x00\x00\x00\x04\x00\x00\x00Cov";
    @memcpy(data[0..header.len], header);
    for ([_]usize{ 0, 417, 834 }) |at| @memcpy(data[10 + tag_len + at ..][0..4], "\xff\xfb\x90\x00");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "c.mp3", .data = data });
    var file = try tmp.dir.openFile(t.io, "c.mp3", .{});
    defer file.close(t.io);
    const got = (try readFile(arena.allocator(), t.io, file)).?;
    try t.expectEqual(44100, got.sample_rate);
    try t.expectEqualStrings("Cov", got.tags.title.?);
}
