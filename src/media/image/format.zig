// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Image container identification. Knows nothing about terminals (ai/SPEC.md §9).
//!
//! Only identification and, for PNG, the header dimensions are implemented;
//! pixel decoding is not. Signatures: PNG (RFC 2083 / W3C PNG spec §5.2),
//! JPEG (SOI marker FFD8FF), GIF (`GIF87a` / `GIF89a`), BMP (`BM`),
//! WebP (RIFF....WEBP).

const std = @import("std");

pub const Format = enum {
    png,
    jpeg,
    gif,
    bmp,
    webp,
    qoi,
    /// PBM, PGM, PPM and PAM.
    netpbm,
    tiff,
    tga,
    pcx,
    /// Drawn by a rasterizer program (decision 0016), not decoded here.
    svg,

    pub fn name(f: Format) []const u8 {
        return switch (f) {
            .png => "PNG",
            .jpeg => "JPEG",
            .gif => "GIF",
            .bmp => "BMP",
            .webp => "WebP",
            .qoi => "QOI",
            .netpbm => "netpbm",
            .tiff => "TIFF",
            .tga => "TGA",
            .pcx => "PCX",
            .svg => "SVG",
        };
    }
};

/// Identify by signature; null when unrecognised.
pub fn sniff(data: []const u8) ?Format {
    if (std.mem.startsWith(u8, data, png_signature)) return .png;
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) return .gif;
    if (std.mem.startsWith(u8, data, "BM")) return .bmp;
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return .webp;
    if (std.mem.startsWith(u8, data, "qoif")) return .qoi;
    // "P1" to "P7" followed by white space.
    if (data.len > 2 and data[0] == 'P' and data[1] >= '1' and data[1] <= '7' and std.ascii.isWhitespace(data[2])) return .netpbm;
    if (std.mem.startsWith(u8, data, "II*\x00") or std.mem.startsWith(u8, data, "MM\x00*")) return .tiff;
    if (pcxSize(data) != null) return .pcx;
    if (tgaHeader(data) != null) return .tga;
    if (looksLikeSvg(data)) return .svg;
    return null;
}

/// Whether `data` is an SVG document: after a byte order mark, white space,
/// the XML declaration, comments and a doctype, an `<svg` element.
pub fn looksLikeSvg(data: []const u8) bool {
    var rest = data;
    if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) rest = rest[3..];
    // Only the head of a file is looked at.
    rest = rest[0..@min(rest.len, 64 * 1024)];
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        if (std.mem.startsWith(u8, rest, "<?")) {
            const end = std.mem.indexOf(u8, rest, "?>") orelse return false;
            rest = rest[end + 2 ..];
        } else if (std.mem.startsWith(u8, rest, "<!--")) {
            const end = std.mem.indexOf(u8, rest, "-->") orelse return false;
            rest = rest[end + 3 ..];
        } else if (std.mem.startsWith(u8, rest, "<!")) {
            // A doctype, which may hold declarations in brackets.
            const open = std.mem.indexOfScalar(u8, rest, '[');
            const close = std.mem.indexOfScalar(u8, rest, '>') orelse return false;
            if (open != null and open.? < close) {
                const end = std.mem.indexOf(u8, rest, "]>") orelse return false;
                rest = rest[end + 2 ..];
            } else rest = rest[close + 1 ..];
        } else break;
    }
    if (!std.mem.startsWith(u8, rest, "<svg") or rest.len < 5) return false;
    return switch (rest[4]) {
        ' ', '\t', '\r', '\n', '>', '/' => true,
        else => false,
    };
}

pub const png_signature = "\x89PNG\r\n\x1a\n";

/// A valid 2x2 RGBA PNG (red, green / blue, white at alpha 128), for tests and
/// for protocol checks that need a real image to send.
pub const sample_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x02\x08\x06\x00\x00\x00\x72\xb6\x0d\x24\x00\x00\x00\x13\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x0c\x81\x34\x08\x34\x00\x00\x49\x49\x09\x78\x28\xa0\xdb\x77\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

pub const Size = struct { width: u32, height: u32 };

pub const PngError = error{ NotPng, TruncatedPng, InvalidPng };

/// Width and height from the PNG IHDR chunk, which must come first
/// (PNG spec §5.6). Does not validate the rest of the file.
pub fn pngSize(data: []const u8) PngError!Size {
    if (!std.mem.startsWith(u8, data, png_signature)) return error.NotPng;
    // signature(8) + length(4) + "IHDR"(4) + width(4) + height(4)
    if (data.len < 24) return error.TruncatedPng;
    if (std.mem.readInt(u32, data[8..12], .big) != 13) return error.InvalidPng;
    if (!std.mem.eql(u8, data[12..16], "IHDR")) return error.InvalidPng;
    const w = std.mem.readInt(u32, data[16..20], .big);
    const h = std.mem.readInt(u32, data[20..24], .big);
    // The spec forbids zero and values above 2^31-1.
    if (w == 0 or h == 0 or w > 0x7fffffff or h > 0x7fffffff) return error.InvalidPng;
    return .{ .width = w, .height = h };
}

/// A minimal valid-looking PNG header for tests: IHDR only.
pub fn testPngHeader(w: u32, h: u32) [24]u8 {
    var b: [24]u8 = undefined;
    @memcpy(b[0..8], png_signature);
    std.mem.writeInt(u32, b[8..12], 13, .big);
    @memcpy(b[12..16], "IHDR");
    std.mem.writeInt(u32, b[16..20], w, .big);
    std.mem.writeInt(u32, b[20..24], h, .big);
    return b;
}

test "sniff" {
    const t = std.testing;
    try t.expectEqual(Format.png, sniff(png_signature ++ "rest").?);
    try t.expectEqual(Format.jpeg, sniff("\xff\xd8\xff\xe0").?);
    try t.expectEqual(Format.gif, sniff("GIF89a....").?);
    try t.expectEqual(Format.bmp, sniff("BM\x00\x00").?);
    try t.expectEqual(Format.webp, sniff("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    try t.expectEqual(Format.qoi, sniff("qoif\x00").?);
    try t.expectEqual(Format.netpbm, sniff("P6\n2 2\n").?);
    try t.expect(sniff("P8\n") == null);
    try t.expect(sniff("Plain text") == null);
    try t.expect(sniff("RIFF\x00\x00\x00\x00WAVE") == null);
    try t.expect(sniff("") == null);
    try t.expectEqual(Format.svg, sniff("<svg xmlns=\"http://www.w3.org/2000/svg\"/>").?);
    try t.expectEqual(Format.svg, sniff("\xef\xbb\xbf<?xml version=\"1.0\"?>\n<!-- c -->\n<!DOCTYPE svg PUBLIC \"a\" \"b\">\n<svg>").?);
    try t.expect(sniff("<svgs></svgs>") == null);
    try t.expect(sniff("<html><svg></svg></html>") == null);
    try t.expect(sniff("hello") == null);
}

test "pngSize" {
    const t = std.testing;
    const h = testPngHeader(640, 480);
    const s = try pngSize(&h);
    try t.expectEqual(@as(u32, 640), s.width);
    try t.expectEqual(@as(u32, 480), s.height);
    try t.expectError(error.TruncatedPng, pngSize(h[0..20]));
    try t.expectError(error.NotPng, pngSize("GIF89a------------------------------"));
    try t.expectError(error.InvalidPng, pngSize(&testPngHeader(0, 5)));
    try t.expectError(error.InvalidPng, pngSize(&testPngHeader(0x80000000, 5)));
    var bad = h;
    bad[12] = 'X';
    try t.expectError(error.InvalidPng, pngSize(&bad));
}

fn le16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

/// Width and height of the first image in a TIFF, from the first directory.
/// Null when the directory is not within `b` or states no size.
pub fn tiffSize(b: []const u8) ?Size {
    if (b.len < 8) return null;
    const order: std.builtin.Endian = if (std.mem.startsWith(u8, b, "II*\x00")) .little else if (std.mem.startsWith(u8, b, "MM\x00*")) .big else return null;
    const ifd: usize = std.mem.readInt(u32, b[4..8], order);
    if (ifd > b.len or b.len - ifd < 2) return null;
    const count: usize = std.mem.readInt(u16, b[ifd..][0..2], order);
    var width: ?u32 = null;
    var height: ?u32 = null;
    var o = ifd + 2;
    var n: usize = 0;
    while (n < count and o + 12 <= b.len) : ({
        n += 1;
        o += 12;
    }) {
        const tag = std.mem.readInt(u16, b[o..][0..2], order);
        if (tag != 256 and tag != 257) continue;
        const kind = std.mem.readInt(u16, b[o + 2 ..][0..2], order);
        const v: u32 = switch (kind) {
            3 => std.mem.readInt(u16, b[o + 8 ..][0..2], order),
            4 => std.mem.readInt(u32, b[o + 8 ..][0..4], order),
            else => continue,
        };
        if (tag == 256) width = v else height = v;
    }
    const w = width orelse return null;
    const h = height orelse return null;
    if (w == 0 or h == 0) return null;
    return .{ .width = w, .height = h };
}

pub const Pcx = struct { size: Size, bits_per_pixel: u16 };

/// The header of a PCX file (version 0 or 2 to 5, run-length coded).
pub fn pcxHeader(b: []const u8) ?Pcx {
    if (b.len < 128 or b[0] != 0x0A or b[2] != 1) return null;
    if (!(b[1] == 0 or (b[1] >= 2 and b[1] <= 5))) return null;
    const bpp = b[3];
    if (bpp != 1 and bpp != 2 and bpp != 4 and bpp != 8) return null;
    const x0 = le16(b, 4);
    const y0 = le16(b, 6);
    const x1 = le16(b, 8);
    const y1 = le16(b, 10);
    if (x1 < x0 or y1 < y0) return null;
    return .{ .size = .{ .width = @as(u32, x1 - x0) + 1, .height = @as(u32, y1 - y0) + 1 }, .bits_per_pixel = @as(u16, bpp) * b[65] };
}

fn pcxSize(b: []const u8) ?Size {
    return (pcxHeader(b) orelse return null).size;
}

pub const Tga = struct { size: Size, bits_per_pixel: u16 };

/// The 18-byte header of a TGA file, which has no signature; only plausible
/// headers are accepted (known image type, colour map flag, depth).
pub fn tgaHeader(b: []const u8) ?Tga {
    if (b.len < 18) return null;
    if (b[1] > 1) return null;
    switch (b[2]) {
        1, 2, 3, 9, 10, 11 => {},
        else => return null,
    }
    const depth = b[16];
    if (depth != 8 and depth != 15 and depth != 16 and depth != 24 and depth != 32) return null;
    // A colour-mapped image has a map; the others do not (or ignore it).
    if ((b[2] == 1 or b[2] == 9) != (b[1] == 1)) return null;
    if (b[17] & 0xC0 != 0) return null;
    const w = le16(b, 12);
    const h = le16(b, 14);
    if (w == 0 or h == 0) return null;
    return .{ .size = .{ .width = w, .height = h }, .bits_per_pixel = depth };
}

test "TIFF, PCX and TGA headers give their sizes; look-alikes are refused" {
    const t = std.testing;
    // Little-endian TIFF, one entry each for width (SHORT 7) and height (LONG 5).
    const tiff = "II*\x00\x08\x00\x00\x00\x02\x00" ++ "\x00\x01\x03\x00\x01\x00\x00\x00\x07\x00\x00\x00" ++ "\x01\x01\x04\x00\x01\x00\x00\x00\x05\x00\x00\x00";
    try t.expectEqual(Size{ .width = 7, .height = 5 }, tiffSize(tiff).?);
    try t.expect(sniff(tiff) == .tiff);
    try t.expect(tiffSize(tiff[0..12]) == null);
    try t.expect(tiffSize("II*\x00\xff\xff\xff\xff") == null);

    var pcx: [128]u8 = @splat(0);
    pcx[0] = 0x0A;
    pcx[1] = 5;
    pcx[2] = 1;
    pcx[3] = 8;
    pcx[8] = 9; // xmax = 9
    pcx[10] = 3; // ymax = 3
    pcx[65] = 3;
    try t.expectEqual(Size{ .width = 10, .height = 4 }, pcxHeader(&pcx).?.size);
    try t.expectEqual(@as(u16, 24), pcxHeader(&pcx).?.bits_per_pixel);
    try t.expect(sniff(&pcx) == .pcx);
    pcx[2] = 0;
    try t.expect(pcxHeader(&pcx) == null);

    var tga: [18]u8 = @splat(0);
    tga[2] = 2;
    tga[12] = 6;
    tga[14] = 2;
    tga[16] = 24;
    try t.expectEqual(Size{ .width = 6, .height = 2 }, tgaHeader(&tga).?.size);
    try t.expect(sniff(&tga) == .tga);
    tga[16] = 7;
    try t.expect(tgaHeader(&tga) == null);
    try t.expect(tgaHeader("plain text, not a picture") == null);
}
