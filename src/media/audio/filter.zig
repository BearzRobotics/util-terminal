// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Criteria that audio metadata can be matched against (agrep).

const std = @import("std");
const info_mod = @import("info.zig");
const Info = info_mod.Info;

pub const Filter = struct {
    /// Bit set over `info_mod.Format`; null means any.
    formats: ?u8 = null,
    codec: ?[]const u8 = null,
    title: ?[]const u8 = null,
    artist: ?[]const u8 = null,
    album: ?[]const u8 = null,
    genre: ?[]const u8 = null,
    min_year: ?u32 = null,
    max_year: ?u32 = null,
    min_duration: ?f64 = null,
    max_duration: ?f64 = null,
    min_sample_rate: ?u32 = null,
    max_sample_rate: ?u32 = null,
    channels: ?u32 = null,
    min_bits: ?u32 = null,
    min_bitrate: ?u64 = null,
    max_bitrate: ?u64 = null,
    min_size: ?u64 = null,
    max_size: ?u64 = null,
    lossless: ?bool = null,
    cover: ?bool = null,
    has_tags: ?bool = null,

    pub fn matches(f: Filter, i: Info, size: u64) bool {
        if (f.formats) |m| if (m & (@as(u8, 1) << @intFromEnum(i.format)) == 0) return false;
        if (f.codec) |t| if (std.ascii.findIgnoreCase(i.codec, t) == null) return false;
        if (!textHas(i.tags.title, f.title)) return false;
        if (!textHas(i.tags.artist, f.artist) and !(f.artist != null and textHas(i.tags.album_artist, f.artist))) return false;
        if (!textHas(i.tags.album, f.album)) return false;
        if (!textHas(i.tags.genre, f.genre)) return false;
        if (f.min_year != null or f.max_year != null) {
            const y = year(i.tags.date) orelse return false;
            if (f.min_year) |m| if (y < m) return false;
            if (f.max_year) |m| if (y > m) return false;
        }
        if (f.min_duration) |m| if ((i.duration orelse return false) < m) return false;
        if (f.max_duration) |m| if ((i.duration orelse return false) > m) return false;
        if (f.min_sample_rate) |m| if ((i.sample_rate orelse return false) < m) return false;
        if (f.max_sample_rate) |m| if ((i.sample_rate orelse return false) > m) return false;
        if (f.channels) |m| if ((i.channels orelse return false) != m) return false;
        if (f.min_bits) |m| if ((i.bits orelse return false) < m) return false;
        if (f.min_bitrate) |m| if ((i.bit_rate orelse return false) < m) return false;
        if (f.max_bitrate) |m| if ((i.bit_rate orelse return false) > m) return false;
        if (f.min_size) |m| if (size < m) return false;
        if (f.max_size) |m| if (size > m) return false;
        if (f.lossless) |w| if (i.lossless != w) return false;
        if (f.cover) |w| if (i.cover != w) return false;
        if (f.has_tags) |w| if (hasAnyTag(i) != w) return false;
        return true;
    }
};

fn textHas(value: ?[]const u8, needle: ?[]const u8) bool {
    const n = needle orelse return true;
    const v = value orelse return false;
    return @import("../meta.zig").containsFold(v, n);
}

pub fn hasAnyTag(i: Info) bool {
    const t = i.tags;
    return t.title != null or t.artist != null or t.album != null or t.album_artist != null or
        t.date != null or t.track != null or t.genre != null or t.comment != null;
}

/// The year at the start of a date tag ("1999", "1999-05-02"); null if absent.
pub fn year(date: ?[]const u8) ?u32 {
    const d = date orelse return null;
    if (d.len < 4) return null;
    return std.fmt.parseInt(u32, d[0..4], 10) catch null;
}

/// Parse "wav,flac,mp3,ogg" (also "opus", "vorbis" for ogg) into a bit set.
pub fn parseFormats(text: []const u8) ?u8 {
    var mask: u8 = 0;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " ");
        const f: info_mod.Format = if (std.ascii.eqlIgnoreCase(name, "wav")) .wav
            else if (std.ascii.eqlIgnoreCase(name, "flac")) .flac
            else if (std.ascii.eqlIgnoreCase(name, "mp3")) .mp3
            else if (std.ascii.eqlIgnoreCase(name, "ogg") or std.ascii.eqlIgnoreCase(name, "opus") or std.ascii.eqlIgnoreCase(name, "vorbis")) .ogg
            else return null;
        mask |= @as(u8, 1) << @intFromEnum(f);
    }
    return if (mask == 0) null else mask;
}

test "text, year, duration and lossless criteria combine with AND" {
    const t = std.testing;
    const i: Info = .{ .format = .flac, .codec = "flac", .lossless = true, .duration = 200, .sample_rate = 96000, .tags = .{ .artist = "The Band", .date = "1999-05-02" } };
    try t.expect((Filter{}).matches(i, 1));
    try t.expect((Filter{ .artist = "band", .min_year = 1990, .max_year = 1999, .lossless = true }).matches(i, 1));
    try t.expect(!(Filter{ .artist = "band", .max_year = 1998 }).matches(i, 1));
    try t.expect(!(Filter{ .title = "x" }).matches(i, 1));
    try t.expect(!(Filter{ .min_duration = 300 }).matches(i, 1));
    try t.expect(!(Filter{ .lossless = false }).matches(i, 1));
    try t.expect(!(Filter{ .channels = 2 }).matches(i, 1));
    try t.expect((Filter{ .formats = parseFormats("flac,wav") }).matches(i, 1));
    try t.expect(!(Filter{ .formats = parseFormats("mp3") }).matches(i, 1));
    try t.expect(parseFormats("aiff") == null);
}

test "year reads the first four digits only" {
    const t = std.testing;
    try t.expectEqual(@as(?u32, 2001), year("2001"));
    try t.expectEqual(@as(?u32, 1980), year("1980-01-01T00:00"));
    try t.expect(year("abc") == null);
    try t.expect(year("20") == null);
    try t.expect(year(null) == null);
}
