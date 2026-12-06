// SPDX-License-Identifier: GPL-2.0-or-later
//! Image metadata read from file headers, without decoding any pixels. Safe
//! to run on damaged or oversized files: every read is bounds-checked and a
//! header that cannot be read gives null.
//!
//! Layouts: PNG spec §11.2.2 (IHDR); JPEG ITU T.81 §B.2.2 (SOFn); GIF89a §18
//! (logical screen descriptor); BMP BITMAPCOREHEADER / BITMAPINFOHEADER; QOI
//! spec header; netpbm man pages (pbm(5), pgm(5), ppm(5), pam(5)); WebP
//! container spec (VP8, VP8L, VP8X).

const std = @import("std");
const Io = std.Io;
const format_mod = @import("format.zig");
const Format = format_mod.Format;

pub const Info = struct {
    format: Format,
    width: u32,
    height: u32,
    /// Colour model as the file states it ("rgb", "rgba", "grayscale",
    /// "palette", "ycbcr", "cmyk", ...); null if the header does not say.
    color: ?[]const u8 = null,
    bits_per_pixel: ?u16 = null,
    /// Whether the file has an alpha channel; null if the header cannot tell.
    alpha: ?bool = null,
    interlaced: ?bool = null,
    /// JPEG: progressive scan. WebP: animation.
    progressive: ?bool = null,
    animated: ?bool = null,
    /// Pixel density in dots per inch, when the file states a physical one.
    dpi_x: ?u32 = null,
    dpi_y: ?u32 = null,
    /// Animation frame count when the header states it (PNG acTL).
    frames: ?u32 = null,

    pub fn pixels(i: Info) u64 {
        return @as(u64, i.width) * i.height;
    }
};

/// Write `text` with control bytes replaced by '?': file names and metadata
/// strings are untrusted and must not be able to inject escape sequences into
/// the terminal.
pub fn writeSafe(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |b| try w.writeByte(if (b < 0x20 or b == 0x7f) '?' else b);
}

pub fn optBool(w: *Io.Writer, v: ?bool) Io.Writer.Error!void {
    try w.writeAll(if (v) |b| (if (b) "true" else "false") else "null");
}

/// Read the header of `data`; null if the format is unknown or the header is
/// truncated or invalid.
pub fn read(data: []const u8) ?Info {
    const f = format_mod.sniff(data) orelse return null;
    return switch (f) {
        .png => png(data),
        .jpeg => jpeg(data),
        .gif => gif(data),
        .bmp => bmp(data),
        .qoi => qoi(data),
        .netpbm => netpbm(data),
        .webp => webp(data),
    };
}

fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}
fn le16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn le32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}
fn be16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

/// Dots per inch from a density in dots per metre, rounded.
fn dpiFromMeter(ppm: u32) u32 {
    return @intCast((@as(u64, ppm) * 254 + 5000) / 10000);
}

fn png(b: []const u8) ?Info {
    if (b.len < 29 or !std.mem.eql(u8, b[12..16], "IHDR")) return null;
    const depth = b[24];
    const ctype = b[25];
    const channels: u16 = switch (ctype) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return null,
    };
    const color: []const u8 = switch (ctype) {
        0 => "grayscale",
        2 => "rgb",
        3 => "palette",
        4 => "grayscale+alpha",
        else => "rgba",
    };
    const w = be32(b, 16);
    const h = be32(b, 20);
    if (w == 0 or h == 0) return null;
    var info: Info = .{
        .format = .png,
        .width = w,
        .height = h,
        .color = color,
        .bits_per_pixel = channels * depth,
        .alpha = ctype == 4 or ctype == 6,
        .interlaced = b[28] == 1,
    };
    // Ancillary chunks before the first IDAT (PNG spec §11.3.2.3, APNG acTL).
    var at: usize = 33; // after IHDR's CRC
    while (at + 8 <= b.len) {
        const len: usize = be32(b, at);
        const kind = b[at + 4 ..][0..4];
        if (std.mem.eql(u8, kind, "IDAT") or std.mem.eql(u8, kind, "IEND")) break;
        const data = at + 8;
        if (std.mem.eql(u8, kind, "pHYs") and len == 9 and data + 9 <= b.len and b[data + 8] == 1) {
            info.dpi_x = dpiFromMeter(be32(b, data));
            info.dpi_y = dpiFromMeter(be32(b, data + 4));
        } else if (std.mem.eql(u8, kind, "acTL") and len == 8 and data + 8 <= b.len) {
            const n = be32(b, data);
            info.frames = n;
            info.animated = n > 1;
        }
        at = data + len + 4; // data + CRC
    }
    return info;
}

fn jpeg(b: []const u8) ?Info {
    var i: usize = 2;
    var dpi: ?[2]u32 = null;
    while (i + 4 <= b.len) {
        if (b[i] != 0xFF) return null;
        const marker = b[i + 1];
        if (marker == 0xFF) {
            i += 1;
            continue;
        }
        // JFIF APP0: units (1 = dpi, 2 = dots per cm), then X and Y density.
        if (marker == 0xE0 and i + 16 <= b.len and std.mem.eql(u8, b[i + 4 ..][0..5], "JFIF\x00")) {
            const units = b[i + 11];
            const dx: u32 = be16(b, i + 12);
            const dy: u32 = be16(b, i + 14);
            if (units == 1) dpi = .{ dx, dy };
            if (units == 2) dpi = .{ (dx * 254 + 50) / 100, (dy * 254 + 50) / 100 };
        }
        if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
            if (i + 10 > b.len) return null;
            const precision = b[i + 4];
            const h = be16(b, i + 5);
            const w = be16(b, i + 7);
            const comps = b[i + 9];
            if (w == 0 or h == 0) return null;
            return .{
                .format = .jpeg,
                .width = w,
                .height = h,
                .color = switch (comps) {
                    1 => "grayscale",
                    3 => "ycbcr",
                    4 => "cmyk",
                    else => null,
                },
                .bits_per_pixel = @as(u16, precision) * comps,
                .alpha = false,
                .progressive = marker == 0xC2 or marker == 0xC6 or marker == 0xCA or marker == 0xCE,
                .dpi_x = if (dpi) |d| (if (d[0] > 0) d[0] else null) else null,
                .dpi_y = if (dpi) |d| (if (d[1] > 0) d[1] else null) else null,
            };
        }
        if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            i += 2;
            continue;
        }
        i += 2 + @as(usize, be16(b, i + 2));
    }
    return null;
}

fn gif(b: []const u8) ?Info {
    if (b.len < 11) return null;
    const w = le16(b, 6);
    const h = le16(b, 8);
    if (w == 0 or h == 0) return null;
    return .{ .format = .gif, .width = w, .height = h, .color = "palette", .bits_per_pixel = 8 };
}

fn bmp(b: []const u8) ?Info {
    if (b.len < 26) return null;
    const header = le32(b, 14);
    var w: u32 = undefined;
    var h: u32 = undefined;
    var bpp: u16 = undefined;
    if (header == 12) {
        w = le16(b, 18);
        h = le16(b, 20);
        bpp = le16(b, 24);
    } else {
        if (b.len < 30) return null;
        w = @abs(std.mem.readInt(i32, b[18..22], .little));
        h = @abs(std.mem.readInt(i32, b[22..26], .little));
        bpp = le16(b, 28);
    }
    if (w == 0 or h == 0) return null;
    var info: Info = .{
        .format = .bmp,
        .width = w,
        .height = h,
        .color = if (bpp <= 8) "palette" else "rgb",
        .bits_per_pixel = bpp,
    };
    // BITMAPINFOHEADER pixels per metre.
    if (header >= 40 and b.len >= 46) {
        const xp = std.mem.readInt(i32, b[38..42], .little);
        const yp = std.mem.readInt(i32, b[42..46], .little);
        if (xp > 0) info.dpi_x = dpiFromMeter(@intCast(xp));
        if (yp > 0) info.dpi_y = dpiFromMeter(@intCast(yp));
    }
    return info;
}

fn qoi(b: []const u8) ?Info {
    if (b.len < 14) return null;
    const channels = b[12];
    if (channels != 3 and channels != 4) return null;
    const w = be32(b, 4);
    const h = be32(b, 8);
    if (w == 0 or h == 0) return null;
    return .{
        .format = .qoi,
        .width = w,
        .height = h,
        .color = if (channels == 4) "rgba" else "rgb",
        .bits_per_pixel = @as(u16, channels) * 8,
        .alpha = channels == 4,
    };
}

/// Next whitespace-separated token of a netpbm header, skipping `#` comments.
fn token(b: []const u8, pos: *usize) ?[]const u8 {
    var i = pos.*;
    while (i < b.len) {
        if (b[i] == '#') {
            while (i < b.len and b[i] != '\n') i += 1;
        } else if (std.ascii.isWhitespace(b[i])) {
            i += 1;
        } else break;
    }
    const start = i;
    while (i < b.len and !std.ascii.isWhitespace(b[i]) and b[i] != '#') i += 1;
    pos.* = i;
    return if (i > start) b[start..i] else null;
}

fn number(b: []const u8, pos: *usize) ?u32 {
    return std.fmt.parseInt(u32, token(b, pos) orelse return null, 10) catch null;
}

fn maxvalBits(maxval: u32) ?u16 {
    if (maxval == 0 or maxval > 65535) return null;
    return if (maxval < 256) 8 else 16;
}

fn netpbm(b: []const u8) ?Info {
    var pos: usize = 2;
    const kind = b[1];
    if (kind == '7') return pam(b);
    const w = number(b, &pos) orelse return null;
    const h = number(b, &pos) orelse return null;
    if (w == 0 or h == 0) return null;
    var info: Info = .{ .format = .netpbm, .width = w, .height = h, .alpha = false };
    switch (kind) {
        '1', '4' => {
            info.color = "bilevel";
            info.bits_per_pixel = 1;
        },
        '2', '5', '3', '6' => {
            const bits = maxvalBits(number(b, &pos) orelse return null) orelse return null;
            const rgb = kind == '3' or kind == '6';
            info.color = if (rgb) "rgb" else "grayscale";
            info.bits_per_pixel = if (rgb) bits * 3 else bits;
        },
        else => return null,
    }
    return info;
}

/// PAM: `P7` then `KEY value` lines up to `ENDHDR`.
fn pam(b: []const u8) ?Info {
    var w: ?u32 = null;
    var h: ?u32 = null;
    var depth: ?u32 = null;
    var maxval: ?u32 = null;
    var tuple: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, b[2..], '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        if (std.mem.eql(u8, l, "ENDHDR")) break;
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse continue;
        const key = l[0..sp];
        const val = std.mem.trim(u8, l[sp + 1 ..], " \t");
        if (std.mem.eql(u8, key, "WIDTH")) w = std.fmt.parseInt(u32, val, 10) catch null;
        if (std.mem.eql(u8, key, "HEIGHT")) h = std.fmt.parseInt(u32, val, 10) catch null;
        if (std.mem.eql(u8, key, "DEPTH")) depth = std.fmt.parseInt(u32, val, 10) catch null;
        if (std.mem.eql(u8, key, "MAXVAL")) maxval = std.fmt.parseInt(u32, val, 10) catch null;
        if (std.mem.eql(u8, key, "TUPLTYPE")) tuple = val;
    } else return null; // no ENDHDR
    const width = w orelse return null;
    const height = h orelse return null;
    const d = depth orelse return null;
    const bits = maxvalBits(maxval orelse return null) orelse return null;
    if (width == 0 or height == 0 or d == 0 or d > 4) return null;
    return .{
        .format = .netpbm,
        .width = width,
        .height = height,
        .color = tuple,
        .bits_per_pixel = @intCast(bits * d),
        .alpha = if (tuple) |t| std.mem.endsWith(u8, t, "_ALPHA") else null,
    };
}

fn webp(b: []const u8) ?Info {
    if (b.len < 20) return null;
    const chunk = b[12..16];
    if (std.mem.eql(u8, chunk, "VP8X")) {
        if (b.len < 30) return null;
        const flags = b[20];
        const w = (@as(u32, b[24]) | @as(u32, b[25]) << 8 | @as(u32, b[26]) << 16) + 1;
        const h = (@as(u32, b[27]) | @as(u32, b[28]) << 8 | @as(u32, b[29]) << 16) + 1;
        return .{ .format = .webp, .width = w, .height = h, .alpha = flags & 0x10 != 0, .animated = flags & 0x02 != 0 };
    }
    if (std.mem.eql(u8, chunk, "VP8L")) {
        if (b.len < 25 or b[20] != 0x2f) return null;
        const bits = le32(b, 21);
        return .{
            .format = .webp,
            .width = (bits & 0x3fff) + 1,
            .height = ((bits >> 14) & 0x3fff) + 1,
            .color = "lossless",
            .alpha = (bits >> 28) & 1 == 1,
        };
    }
    if (std.mem.eql(u8, chunk, "VP8 ")) {
        if (b.len < 30 or !std.mem.eql(u8, b[23..26], "\x9d\x01\x2a")) return null;
        const w = le16(b, 26) & 0x3fff;
        const h = le16(b, 28) & 0x3fff;
        if (w == 0 or h == 0) return null;
        return .{ .format = .webp, .width = w, .height = h, .color = "lossy", .alpha = false };
    }
    return null;
}

test "PNG: sample image" {
    const i = read(format_mod.sample_png).?;
    try std.testing.expectEqual(Format.png, i.format);
    try std.testing.expectEqual(@as(u32, 2), i.width);
    try std.testing.expectEqual(@as(u32, 2), i.height);
    try std.testing.expectEqualStrings("rgba", i.color.?);
    try std.testing.expectEqual(@as(?u16, 32), i.bits_per_pixel);
    try std.testing.expectEqual(@as(?bool, true), i.alpha);
    try std.testing.expectEqual(@as(?bool, false), i.interlaced);
    try std.testing.expectEqual(@as(u64, 4), i.pixels());
}

test "PNG: pHYs density and acTL frame count" {
    const t = std.testing;
    const head = format_mod.sample_png[0..33];
    var b: [33 + 21 + 20 + 12]u8 = undefined;
    @memcpy(b[0..33], head);
    std.mem.writeInt(u32, b[33..37], 9, .big);
    @memcpy(b[37..41], "pHYs");
    std.mem.writeInt(u32, b[41..45], 11811, .big); // 300 dpi
    std.mem.writeInt(u32, b[45..49], 5906, .big); // 150 dpi
    b[49] = 1;
    @memset(b[50..54], 0);
    std.mem.writeInt(u32, b[54..58], 8, .big);
    @memcpy(b[58..62], "acTL");
    std.mem.writeInt(u32, b[62..66], 3, .big);
    std.mem.writeInt(u32, b[66..70], 0, .big);
    @memset(b[70..74], 0);
    std.mem.writeInt(u32, b[74..78], 0, .big);
    @memcpy(b[78..82], "IDAT");
    @memset(b[82..86], 0);
    const i = read(&b).?;
    try t.expectEqual(@as(?u32, 300), i.dpi_x);
    try t.expectEqual(@as(?u32, 150), i.dpi_y);
    try t.expectEqual(@as(?u32, 3), i.frames);
    try t.expectEqual(@as(?bool, true), i.animated);
    // Truncation inside the chunk list never crashes.
    var cut: usize = 33;
    while (cut < b.len) : (cut += 1) _ = read(b[0..cut]);
}

test "JPEG JFIF density and BMP pixels per metre" {
    const t = std.testing;
    const jf = "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x01\x00\x48\x00\x48\x00\x00" ++ "\xff\xc0\x00\x11\x08\x00\x03\x00\x05\x03";
    const i = read(jf).?;
    try t.expectEqual(@as(?u32, 72), i.dpi_x);
    try t.expectEqual(@as(?u32, 72), i.dpi_y);
    var b: [46]u8 = @splat(0);
    b[0] = 'B';
    b[1] = 'M';
    b[14] = 40;
    b[18] = 2;
    b[22] = 2;
    b[28] = 24;
    std.mem.writeInt(i32, b[38..42], 2835, .little);
    std.mem.writeInt(i32, b[42..46], 2835, .little);
    try t.expectEqual(@as(?u32, 72), read(&b).?.dpi_x);
}

test "PNG: truncated, unknown colour type and zero size give null" {
    const t = std.testing;
    try t.expect(read(format_mod.sample_png[0..28]) == null);
    var bad: [33]u8 = undefined;
    @memcpy(&bad, format_mod.sample_png[0..33]);
    bad[25] = 5;
    try t.expect(read(&bad) == null);
    bad[25] = 6;
    bad[19] = 0; // width low byte; width was 2
    try t.expect(read(&bad) == null);
}

test "JPEG: baseline and progressive frames" {
    const t = std.testing;
    // SOI, APP0 (length 4, two bytes of payload), SOF0 16-bit height 3, width 5, 3 components.
    const base = "\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x00\x03\x00\x05\x03";
    const i = read(base).?;
    try t.expectEqual(@as(u32, 5), i.width);
    try t.expectEqual(@as(u32, 3), i.height);
    try t.expectEqualStrings("ycbcr", i.color.?);
    try t.expectEqual(@as(?u16, 24), i.bits_per_pixel);
    try t.expectEqual(@as(?bool, false), i.progressive);
    var prog = base.*;
    prog[9] = 0xc2;
    try t.expectEqual(@as(?bool, true), read(&prog).?.progressive);
    try t.expect(read(base[0..14]) == null);
}

test "GIF, BMP and QOI headers" {
    const t = std.testing;
    const g = read("GIF89a\x0a\x00\x14\x00\x80\x00\x00").?;
    try t.expectEqual(@as(u32, 10), g.width);
    try t.expectEqual(@as(u32, 20), g.height);

    var b: [30]u8 = @splat(0);
    b[0] = 'B';
    b[1] = 'M';
    b[14] = 40;
    std.mem.writeInt(i32, b[18..22], 7, .little);
    std.mem.writeInt(i32, b[22..26], -9, .little); // top-down bitmap
    b[28] = 24;
    const bm = read(&b).?;
    try t.expectEqual(@as(u32, 7), bm.width);
    try t.expectEqual(@as(u32, 9), bm.height);
    try t.expectEqual(@as(?u16, 24), bm.bits_per_pixel);

    var q: [14]u8 = @splat(0);
    @memcpy(q[0..4], "qoif");
    std.mem.writeInt(u32, q[4..8], 3, .big);
    std.mem.writeInt(u32, q[8..12], 4, .big);
    q[12] = 4;
    const qi = read(&q).?;
    try t.expectEqual(@as(?bool, true), qi.alpha);
    q[12] = 2;
    try t.expect(read(&q) == null);
}

test "netpbm: P1, P6 with a comment, and PAM" {
    const t = std.testing;
    const p1 = read("P1\n3 2\n0 1 0\n").?;
    try t.expectEqual(@as(u32, 3), p1.width);
    try t.expectEqualStrings("bilevel", p1.color.?);
    const p6 = read("P6\n# made by hand\n4 5\n255\n").?;
    try t.expectEqual(@as(u32, 4), p6.width);
    try t.expectEqual(@as(u32, 5), p6.height);
    try t.expectEqual(@as(?u16, 24), p6.bits_per_pixel);
    const p5 = read("P5 2 2 65535 ").?;
    try t.expectEqual(@as(?u16, 16), p5.bits_per_pixel);
    const pam_i = read("P7\nWIDTH 6\nHEIGHT 7\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n").?;
    try t.expectEqual(@as(u32, 6), pam_i.width);
    try t.expectEqual(@as(?bool, true), pam_i.alpha);
    try t.expectEqual(@as(?u16, 32), pam_i.bits_per_pixel);
    try t.expect(read("P7\nWIDTH 6\nHEIGHT 7\n") == null); // no ENDHDR
    try t.expect(read("P6\n0 5\n255\n") == null);
    try t.expect(read("P6\n4 5\n0\n") == null);
}

test "WebP: lossy, lossless and extended headers" {
    const t = std.testing;
    var x: [30]u8 = @splat(0);
    @memcpy(x[0..4], "RIFF");
    @memcpy(x[8..12], "WEBP");
    @memcpy(x[12..16], "VP8X");
    x[20] = 0x12; // alpha + animation
    x[24] = 99; // width 100
    x[27] = 49; // height 50
    const e = read(&x).?;
    try t.expectEqual(@as(u32, 100), e.width);
    try t.expectEqual(@as(u32, 50), e.height);
    try t.expectEqual(@as(?bool, true), e.alpha);
    try t.expectEqual(@as(?bool, true), e.animated);

    var l: [25]u8 = @splat(0);
    @memcpy(l[0..4], "RIFF");
    @memcpy(l[8..12], "WEBP");
    @memcpy(l[12..16], "VP8L");
    l[20] = 0x2f;
    std.mem.writeInt(u32, l[21..25], 7 | (3 << 14) | (1 << 28), .little);
    const ll = read(&l).?;
    try t.expectEqual(@as(u32, 8), ll.width);
    try t.expectEqual(@as(u32, 4), ll.height);
    try t.expectEqual(@as(?bool, true), ll.alpha);

    var y: [30]u8 = @splat(0);
    @memcpy(y[0..4], "RIFF");
    @memcpy(y[8..12], "WEBP");
    @memcpy(y[12..16], "VP8 ");
    @memcpy(y[23..26], "\x9d\x01\x2a");
    y[26] = 16;
    y[28] = 9;
    const lo = read(&y).?;
    try t.expectEqual(@as(u32, 16), lo.width);
    try t.expectEqual(@as(u32, 9), lo.height);
    try t.expect(read(y[0..29]) == null);
}

test "unknown data and every truncation of valid headers never crash" {
    try std.testing.expect(read("hello world") == null);
    var cut: usize = 0;
    while (cut < format_mod.sample_png.len) : (cut += 1) _ = read(format_mod.sample_png[0..cut]);
}
