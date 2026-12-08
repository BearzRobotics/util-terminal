// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Writing a decoded picture in another format. PNG is written here; for the
//! rest ffmpeg is handed the raw pixels, so it never parses the user's file.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Format = enum {
    png,
    jpg,
    webp,
    gif,
    bmp,
    tiff,
    qoi,
    ppm,

    /// The format a name's extension asks for.
    pub fn fromExtension(ext: []const u8) ?Format {
        var buf: [8]u8 = undefined;
        if (ext.len == 0 or ext.len > buf.len) return null;
        const low = std.ascii.lowerString(&buf, ext);
        if (std.mem.eql(u8, low, "jpeg")) return .jpg;
        if (std.mem.eql(u8, low, "tif")) return .tiff;
        return std.meta.stringToEnum(Format, low);
    }

    /// Whether see-through parts must be filled in. (ffmpeg's BMP and PPM
    /// have no alpha, and it would show whatever colour lies underneath.)
    pub fn flattens(f: Format) bool {
        return f == .jpg or f == .bmp or f == .ppm;
    }

    pub fn hasQuality(f: Format) bool {
        return f == .jpg or f == .webp;
    }
};

pub const Options = struct {
    format: Format,
    /// 1 to 100; JPEG and WebP.
    quality: u8 = 90,
    /// WebP without loss.
    lossless: bool = false,
};

/// Mix `rgba` onto an opaque `colour`.
pub fn flatten(rgba: []u8, colour: [3]u8) void {
    var i: usize = 0;
    while (i + 4 <= rgba.len) : (i += 4) {
        const a: u32 = rgba[i + 3];
        if (a == 255) continue;
        for (0..3) |c| rgba[i + c] = @intCast((@as(u32, rgba[i + c]) * a + @as(u32, colour[c]) * (255 - a) + 127) / 255);
        rgba[i + 3] = 255;
    }
}

/// "#rrggbb" or "rrggbb".
pub fn parseColour(text: []const u8) ?[3]u8 {
    const hex = if (std.mem.startsWith(u8, text, "#")) text[1..] else text;
    if (hex.len != 6) return null;
    var out: [3]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

/// The command that reads raw RGBA from its standard input and writes
/// `output`, a `file:` name that must not exist.
pub fn argv(arena: Allocator, output: []const u8, width: usize, height: usize, o: Options) Allocator.Error![]const []const u8 {
    std.debug.assert(o.format != .png);
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{
        "ffmpeg",                                                     "-v", "error",    "-nostdin",  "-n",   "-protocol_whitelist",
        "pipe",                                                       "-f", "rawvideo", "-pix_fmt",  "rgba", "-video_size",
        try std.fmt.allocPrint(arena, "{d}x{d}", .{ width, height }), "-i", "pipe:0",   "-frames:v", "1",
    });
    switch (o.format) {
        .png => unreachable,
        .jpg => {
            // ffmpeg's scale for JPEG runs from 2 (best) to 31.
            const q = 2 + (100 - @as(u32, o.quality)) * 29 / 99;
            try a.appendSlice(arena, &.{ "-pix_fmt", "yuvj420p", "-c:v", "mjpeg", "-q:v", try std.fmt.allocPrint(arena, "{d}", .{q}) });
        },
        .webp => {
            try a.appendSlice(arena, &.{ "-c:v", "libwebp" });
            if (o.lossless)
                try a.appendSlice(arena, &.{ "-lossless", "1" })
            else
                try a.appendSlice(arena, &.{ "-quality", try std.fmt.allocPrint(arena, "{d}", .{o.quality}) });
        },
        .gif => try a.appendSlice(arena, &.{ "-vf", "split[a][b];[a]palettegen=reserve_transparent=1[p];[b][p]paletteuse" }),
        .bmp => try a.appendSlice(arena, &.{ "-pix_fmt", "bgr24", "-c:v", "bmp" }),
        .tiff => try a.appendSlice(arena, &.{ "-c:v", "tiff" }),
        .qoi => try a.appendSlice(arena, &.{ "-c:v", "qoi" }),
        .ppm => try a.appendSlice(arena, &.{ "-pix_fmt", "rgb24", "-c:v", "ppm" }),
    }
    // Muxers that take the name as it is: the usual one for pictures would
    // read a '%' in it as a numbering pattern.
    try a.appendSlice(arena, &.{ "-f", switch (o.format) {
        .webp => "webp",
        .gif => "gif",
        else => "image2pipe",
    }, output });
    return a.items;
}

test "formats, colours and flattening" {
    const t = std.testing;
    try t.expectEqual(Format.jpg, Format.fromExtension("JPEG").?);
    try t.expectEqual(Format.tiff, Format.fromExtension("tif").?);
    try t.expect(Format.fromExtension("exe") == null and Format.fromExtension("") == null);
    try t.expectEqual([3]u8{ 0x10, 0x20, 0xff }, parseColour("#1020ff").?);
    try t.expect(parseColour("red") == null and parseColour("12345g") == null);
    var px = [_]u8{ 0, 0, 0, 0, 200, 100, 0, 128 };
    flatten(&px, .{ 255, 255, 255 });
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 227, 177, 127, 255 }, &px);
}
