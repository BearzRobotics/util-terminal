// SPDX-License-Identifier: GPL-2.0-or-later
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

    pub fn name(f: Format) []const u8 {
        return switch (f) {
            .png => "PNG",
            .jpeg => "JPEG",
            .gif => "GIF",
            .bmp => "BMP",
            .webp => "WebP",
            .qoi => "QOI",
            .netpbm => "netpbm",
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
    return null;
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
