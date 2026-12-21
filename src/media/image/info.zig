// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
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
    /// Embedded colour profile name (PNG iCCP or sRGB, JPEG ICC description);
    /// copied here so it stays valid when the file buffer is reused.
    icc_buf: [icc_max]u8 = undefined,
    icc_len: u8 = 0,

    pub const icc_max = 48;

    pub fn icc(i: *const Info) ?[]const u8 {
        return if (i.icc_len == 0) null else i.icc_buf[0..i.icc_len];
    }

    /// Store `name` as the profile name: control and non-ASCII bytes become
    /// '?', long names are cut. Empty names are ignored.
    pub fn setIcc(i: *Info, name: []const u8) void {
        const n = @min(name.len, icc_max);
        if (n == 0) return;
        for (name[0..n], 0..) |c, k| i.icc_buf[k] = if (c < 0x20 or c >= 0x7f) '?' else c;
        i.icc_len = @intCast(n);
    }

    pub fn pixels(i: Info) u64 {
        return @as(u64, i.width) * i.height;
    }
};

/// File names and metadata strings are untrusted: see `media/document/text.zig`.
pub const writeSafe = @import("../document/text.zig").writeSafe;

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
        .tiff => blk: {
            const sz = format_mod.tiffSize(data) orelse break :blk null;
            break :blk .{ .format = .tiff, .width = sz.width, .height = sz.height };
        },
        .tga => blk: {
            const h = format_mod.tgaHeader(data) orelse break :blk null;
            break :blk .{ .format = .tga, .width = h.size.width, .height = h.size.height, .bits_per_pixel = h.bits_per_pixel };
        },
        .svg => svg(data),
        .pcx => blk: {
            const h = format_mod.pcxHeader(data) orelse break :blk null;
            break :blk .{ .format = .pcx, .width = h.size.width, .height = h.size.height, .bits_per_pixel = h.bits_per_pixel };
        },
    };
}

/// The size an SVG is drawn at: its `width` and `height` when both are
/// lengths, else the `viewBox` (SVG 1.1 §7.1, §5.1). Percentages and font
/// units say nothing without a viewport, so they are skipped.
fn svg(data: []const u8) ?Info {
    const head = data[0..@min(data.len, 64 * 1024)];
    const start = std.mem.indexOf(u8, head, "<svg") orelse return null;
    const end = std.mem.indexOfScalarPos(u8, head, start, '>') orelse head.len;
    const tag = head[start..end];
    var w: ?f64 = null;
    var h: ?f64 = null;
    if (svgAttr(tag, "width")) |v| w = svgLength(v);
    if (svgAttr(tag, "height")) |v| h = svgLength(v);
    if (w == null or h == null) if (svgAttr(tag, "viewBox")) |v| {
        var it = std.mem.tokenizeAny(u8, v, " ,\t\r\n");
        _ = it.next();
        _ = it.next();
        const vw = std.fmt.parseFloat(f64, it.next() orelse "") catch return null;
        const vh = std.fmt.parseFloat(f64, it.next() orelse "") catch return null;
        // One side given: the other follows the box's proportions.
        if (w == null and h != null and vh > 0) w = h.? * vw / vh;
        if (h == null and w != null and vw > 0) h = w.? * vh / vw;
        if (w == null and h == null) {
            w = vw;
            h = vh;
        }
    };
    const fw = w orelse return null;
    const fh = h orelse return null;
    if (!(fw >= 0.5 and fh >= 0.5 and fw <= 1e6 and fh <= 1e6)) return null;
    return .{ .format = .svg, .width = @intFromFloat(@round(fw)), .height = @intFromFloat(@round(fh)), .alpha = true };
}

/// The value of attribute `name` in the text of a tag, in either quote.
fn svgAttr(tag: []const u8, name: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, tag, from, name)) |at| {
        from = at + name.len;
        if (at == 0 or !std.ascii.isWhitespace(tag[at - 1])) continue;
        var i = from;
        while (i < tag.len and std.ascii.isWhitespace(tag[i])) i += 1;
        if (i >= tag.len or tag[i] != '=') continue;
        i += 1;
        while (i < tag.len and std.ascii.isWhitespace(tag[i])) i += 1;
        if (i >= tag.len or (tag[i] != '"' and tag[i] != '\'')) continue;
        const close = std.mem.indexOfScalarPos(u8, tag, i + 1, tag[i]) orelse return null;
        return tag[i + 1 .. close];
    }
    return null;
}

/// A length in CSS pixels (96 to the inch); null for a percentage, font unit
/// or anything unreadable.
fn svgLength(text: []const u8) ?f64 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    var n: usize = 0;
    while (n < t.len and (std.ascii.isDigit(t[n]) or t[n] == '.' or t[n] == '-' or t[n] == '+')) n += 1;
    const v = std.fmt.parseFloat(f64, t[0..n]) catch return null;
    const unit = t[n..];
    const k: f64 = if (unit.len == 0 or std.mem.eql(u8, unit, "px")) 1 else if (std.mem.eql(u8, unit, "pt")) 4.0 / 3.0 else if (std.mem.eql(u8, unit, "pc")) 16 else if (std.mem.eql(u8, unit, "in")) 96 else if (std.mem.eql(u8, unit, "cm")) @as(f64, 96) / 2.54 else if (std.mem.eql(u8, unit, "mm")) @as(f64, 96) / 25.4 else return null;
    return v * k;
}

test "SVG sizes come from width and height, or the viewBox" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 64), svg("<svg xmlns='x' width=\"64\" height='32px'>").?.width);
    try t.expectEqual(@as(u32, 32), svg("<svg width=\"64\" height='32px'>").?.height);
    const v = svg("<svg viewBox=\"0 0 24 12\" width=\"100%\">").?;
    try t.expectEqual(@as(u32, 24), v.width);
    try t.expectEqual(@as(u32, 12), v.height);
    try t.expectEqual(@as(u32, 96), svg("<svg width=\"1in\" height=\"1in\">").?.width);
    try t.expect(svg("<svg>") == null);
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
        } else if (std.mem.eql(u8, kind, "iCCP") and len >= 2 and data + @min(len, 81) <= b.len) {
            const avail = b[data..@min(data + len, b.len)];
            const nul = std.mem.indexOfScalar(u8, avail[0..@min(avail.len, 80)], 0) orelse 0;
            info.setIcc(avail[0..nul]);
        } else if (std.mem.eql(u8, kind, "sRGB") and info.icc_len == 0) {
            info.setIcc("sRGB");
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
    var icc_name: ?[]const u8 = null;
    var icc_tmp: [Info.icc_max]u8 = undefined;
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
        // ICC profile (APP2): only the first chunk is read, which holds the
        // tag table in practice.
        if (marker == 0xE2 and icc_name == null and i + 18 <= b.len and std.mem.eql(u8, b[i + 4 ..][0..12], "ICC_PROFILE\x00")) {
            const seg_end = @min(i + 2 + @as(usize, be16(b, i + 2)), b.len);
            if (seg_end > i + 18) {
                if (iccDescription(b[i + 18 .. seg_end], &icc_tmp)) |n| icc_name = icc_tmp[0..n];
            }
        }
        if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
            if (i + 10 > b.len) return null;
            const precision = b[i + 4];
            const h = be16(b, i + 5);
            const w = be16(b, i + 7);
            const comps = b[i + 9];
            if (w == 0 or h == 0) return null;
            var info: Info = .{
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
            if (icc_name) |n| info.setIcc(n);
            return info;
        }
        if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            i += 2;
            continue;
        }
        i += 2 + @as(usize, be16(b, i + 2));
    }
    return null;
}

/// The profile description from an ICC profile (ICC.1 §7.2, §10.13, §10.15),
/// written ASCII-only into `out`; the length, or null if absent or malformed.
fn iccDescription(p: []const u8, out: []u8) ?usize {
    if (p.len < 132) return null;
    const count = be32(p, 128);
    if (count > 200) return null;
    var k: usize = 0;
    while (k < count) : (k += 1) {
        const at = 132 + k * 12;
        if (at + 12 > p.len) return null;
        if (!std.mem.eql(u8, p[at..][0..4], "desc")) continue;
        const off: usize = be32(p, at + 4);
        const size: usize = be32(p, at + 8);
        if (off > p.len or size > p.len - off or size < 12) return null;
        const t = p[off .. off + size];
        var n: usize = 0;
        if (std.mem.eql(u8, t[0..4], "desc")) {
            const len: usize = be32(t, 8);
            if (len > t.len - 12) return null;
            for (t[12 .. 12 + len]) |c| {
                if (c == 0) break;
                if (n == out.len) break;
                out[n] = c;
                n += 1;
            }
        } else if (std.mem.eql(u8, t[0..4], "mluc")) {
            if (t.len < 28 or be32(t, 8) == 0) return null;
            const slen: usize = be32(t, 20);
            const soff: usize = be32(t, 24);
            if (soff > t.len or slen > t.len - soff) return null;
            var q: usize = 0;
            while (q + 1 < slen and n < out.len) : (q += 2) {
                const u = be16(t, soff + q);
                if (u == 0) break;
                out[n] = if (u < 0x80) @intCast(u) else '?';
                n += 1;
            }
        } else return null;
        return if (n == 0) null else n;
    }
    return null;
}

/// What a walk over GIF blocks found. `complete` is true when the trailer was
/// reached inside the bytes given.
const GifScan = struct { frames: u32 = 0, transparent: bool = false, complete: bool = false };

fn gifScan(b: []const u8) GifScan {
    var r: GifScan = .{};
    if (b.len < 13) return r;
    var at: usize = 13;
    if (b[10] & 0x80 != 0) at += @as(usize, 3) << @intCast((b[10] & 7) + 1);
    while (at < b.len) {
        switch (b[at]) {
            0x3B => {
                r.complete = true;
                return r;
            },
            0x21 => {
                if (at + 2 > b.len) return r;
                const label = b[at + 1];
                at += 2;
                if (label == 0xF9 and at + 2 <= b.len and b[at] >= 4 and at + 2 <= b.len and b[at + 1] & 1 != 0) r.transparent = true;
                at = skipSubBlocks(b, at) orelse return r;
            },
            0x2C => {
                if (at + 10 > b.len) return r;
                const packed_byte = b[at + 9];
                at += 10;
                if (packed_byte & 0x80 != 0) at += @as(usize, 3) << @intCast((packed_byte & 7) + 1);
                at += 1; // LZW minimum code size
                if (at > b.len) return r;
                r.frames += 1;
                at = skipSubBlocks(b, at) orelse return r;
            },
            else => return r, // damaged
        }
    }
    return r;
}

/// Position after a run of GIF data sub-blocks starting at `at`; null if the
/// bytes run out first.
fn skipSubBlocks(b: []const u8, start: usize) ?usize {
    var at = start;
    while (at < b.len) {
        const n = b[at];
        at += 1 + @as(usize, n);
        if (n == 0) return at;
    }
    return null;
}

fn gif(b: []const u8) ?Info {
    if (b.len < 11) return null;
    const w = le16(b, 6);
    const h = le16(b, 8);
    if (w == 0 or h == 0) return null;
    var info: Info = .{ .format = .gif, .width = w, .height = h, .color = "palette", .bits_per_pixel = 8 };
    const scan = gifScan(b);
    if (scan.frames >= 2) info.animated = true;
    if (scan.complete) {
        info.frames = scan.frames;
        info.animated = scan.frames > 1;
    }
    if (scan.transparent) info.alpha = true else if (scan.complete) info.alpha = false;
    return info;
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
        var info: Info = .{ .format = .webp, .width = w, .height = h, .alpha = flags & 0x10 != 0, .animated = flags & 0x02 != 0 };
        if (info.animated == true) {
            var frames: u32 = 0;
            var at: usize = 12;
            const riff_end = @as(usize, le32(b, 4)) + 8;
            while (at + 8 <= b.len) {
                const size: usize = le32(b, at + 4);
                if (std.mem.eql(u8, b[at..][0..4], "ANMF")) frames += 1;
                at += 8 + size + (size & 1);
            }
            if (riff_end <= b.len and at >= riff_end) info.frames = frames;
        }
        return info;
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

test "GIF: frame count, transparency and truncation" {
    const t = std.testing;
    // header, 1x1 screen with no global table, GCE with transparency, two 1x1 frames, trailer
    const frame = "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x01\x44\x00";
    const gce = "\x21\xf9\x04\x01\x00\x00\x00\x00";
    const g = "GIF89a\x01\x00\x01\x00\x00\x00\x00" ++ gce ++ frame ++ frame ++ "\x3b";
    const i = read(g).?;
    try t.expectEqual(@as(?u32, 2), i.frames);
    try t.expectEqual(@as(?bool, true), i.animated);
    try t.expectEqual(@as(?bool, true), i.alpha);
    const one = read("GIF89a\x01\x00\x01\x00\x00\x00\x00" ++ frame ++ "\x3b").?;
    try t.expectEqual(@as(?u32, 1), one.frames);
    try t.expectEqual(@as(?bool, false), one.animated);
    try t.expectEqual(@as(?bool, false), one.alpha);
    // Cut off before the trailer: frames unknown, but two seen means animated.
    const cut = read(g[0 .. g.len - 1]).?;
    try t.expectEqual(@as(?u32, null), cut.frames);
    try t.expectEqual(@as(?bool, true), cut.animated);
    var n: usize = 0;
    while (n < g.len) : (n += 1) _ = read(g[0..n]);
}

test "ICC profile names: PNG iCCP and sRGB, JPEG desc and mluc" {
    const t = std.testing;
    const head = format_mod.sample_png[0..33];
    var b: [33 + 8 + 12 + 4 + 12]u8 = undefined;
    @memcpy(b[0..33], head);
    std.mem.writeInt(u32, b[33..37], 12, .big);
    @memcpy(b[37..41], "iCCP");
    @memcpy(b[41..52], "Display P3\x00");
    b[52] = 0;
    @memset(b[53..57], 0);
    std.mem.writeInt(u32, b[57..61], 0, .big);
    @memcpy(b[61..65], "IDAT");
    @memset(b[65..69], 0);
    const i = read(b[0..69]).?;
    try t.expectEqualStrings("Display P3", i.icc().?);

    // A profile with one 'desc' tag.
    var p: [200]u8 = @splat(0);
    std.mem.writeInt(u32, p[128..132], 1, .big);
    @memcpy(p[132..136], "desc");
    std.mem.writeInt(u32, p[136..140], 144, .big);
    std.mem.writeInt(u32, p[140..144], 32, .big);
    @memcpy(p[144..148], "desc");
    std.mem.writeInt(u32, p[152..156], 5, .big);
    @memcpy(p[156..161], "sRGB\x00");
    var out: [Info.icc_max]u8 = undefined;
    const n = iccDescription(&p, &out).?;
    try t.expectEqualStrings("sRGB", out[0..n]);
    // 'mluc' with "Hi" in UTF-16BE.
    @memcpy(p[144..148], "mluc");
    std.mem.writeInt(u32, p[152..156], 1, .big);
    std.mem.writeInt(u32, p[156..160], 12, .big);
    std.mem.writeInt(u32, p[164..168], 4, .big); // string length
    std.mem.writeInt(u32, p[168..172], 28, .big); // offset in tag
    @memcpy(p[172..176], "\x00H\x00i");
    const m = iccDescription(&p, &out).?;
    try t.expectEqualStrings("Hi", out[0..m]);
    // Bad offsets and truncations never crash.
    var cut: usize = 0;
    while (cut < p.len) : (cut += 1) _ = iccDescription(p[0..cut], &out);
    std.mem.writeInt(u32, p[136..140], 0xffffffff, .big);
    try t.expect(iccDescription(&p, &out) == null);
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
