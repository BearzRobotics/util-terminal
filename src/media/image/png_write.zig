// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Writing 8-bit RGBA pictures as PNG files, with the standard library's
//! deflate. Knows nothing about terminals. Each row picks whichever of the
//! None, Sub and Up filters leaves the smallest sum of absolute values, the
//! usual cheap rule.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const Text = struct { key: []const u8, value: []const u8 };

pub const Error = error{ OutOfMemory, InvalidSize, TextTooLong };

/// Encode `rgba` (`width` x `height`, rows top to bottom) as a PNG. `text`
/// entries become tEXt chunks (Latin-1 in the PNG; callers pass ASCII or
/// percent-encoded text). `opaque_only` writes RGB with no alpha channel,
/// which is smaller; it is only correct when every alpha is 255.
pub fn encode(gpa: Allocator, rgba: []const u8, width: u32, height: u32, text: []const Text, opaque_only: bool) Error![]u8 {
    if (width == 0 or height == 0) return error.InvalidSize;
    const px: usize = if (opaque_only) 3 else 4;
    const w: usize = width;
    if (rgba.len != w * height * 4) return error.InvalidSize;
    const stride = w * px;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = if (opaque_only) 2 else 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(gpa, &out, "IHDR", &ihdr);

    for (text) |t| {
        if (t.key.len == 0 or t.key.len > 79 or t.value.len > 64 * 1024) return error.TextTooLong;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        try body.appendSlice(gpa, t.key);
        try body.append(gpa, 0);
        try body.appendSlice(gpa, t.value);
        try chunk(gpa, &out, "tEXt", body.items);
    }

    // Filtered scanlines.
    const filtered = try gpa.alloc(u8, (stride + 1) * height);
    defer gpa.free(filtered);
    const row = try gpa.alloc(u8, stride);
    defer gpa.free(row);
    const prev = try gpa.alloc(u8, stride);
    defer gpa.free(prev);
    @memset(prev, 0);
    var best: [3][]u8 = undefined;
    const sub = try gpa.alloc(u8, stride);
    defer gpa.free(sub);
    const up = try gpa.alloc(u8, stride);
    defer gpa.free(up);
    best = .{ row, sub, up };
    for (0..height) |y| {
        const src = rgba[y * w * 4 ..][0 .. w * 4];
        if (opaque_only) {
            for (0..w) |x| @memcpy(row[x * 3 ..][0..3], src[x * 4 ..][0..3]);
        } else @memcpy(row, src);
        for (0..stride) |i| {
            const left: u8 = if (i >= px) row[i - px] else 0;
            sub[i] = row[i] -% left;
            up[i] = row[i] -% prev[i];
        }
        var choice: usize = 0;
        var lowest: u64 = std.math.maxInt(u64);
        for (best, 0..) |c, k| {
            var sum: u64 = 0;
            for (c) |b| sum += if (b < 128) b else 256 - @as(u64, b);
            if (sum < lowest) {
                lowest = sum;
                choice = k;
            }
        }
        const dst = filtered[y * (stride + 1) ..][0 .. stride + 1];
        dst[0] = @intCast(choice); // filter types 0 None, 1 Sub, 2 Up match the order of `best`
        @memcpy(dst[1..], best[choice]);
        @memcpy(prev, row);
    }

    // zlib stream.
    var z: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(gpa, 4096) catch return error.OutOfMemory;
    defer z.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var comp = flate.Compress.init(&z.writer, &window, .zlib, .default) catch return error.OutOfMemory;
    comp.writer.writeAll(filtered) catch return error.OutOfMemory;
    comp.finish() catch return error.OutOfMemory;
    try chunk(gpa, &out, "IDAT", z.written());
    try chunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(gpa: Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) Allocator.Error!void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(gpa, &c);
}

/// True when every pixel is fully opaque.
pub fn isOpaque(rgba: []const u8) bool {
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) if (rgba[i] != 255) return false;
    return true;
}

test "encode makes a PNG the decoder reads back" {
    const t = std.testing;
    const decode = @import("decode.zig");
    var px: [4 * 3 * 4]u8 = undefined;
    for (0..12) |i| {
        px[i * 4] = @intCast(i * 20);
        px[i * 4 + 1] = @intCast(255 - i * 10);
        px[i * 4 + 2] = 7;
        px[i * 4 + 3] = if (i == 5) 128 else 255;
    }
    const png = try encode(t.allocator, &px, 4, 3, &.{.{ .key = "Thumb::URI", .value = "file:///x" }}, false);
    defer t.allocator.free(png);
    try t.expect(std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n"));
    try t.expect(std.mem.indexOf(u8, png, "tEXtThumb::URI\x00file:///x") != null);
    decode.isolate_decoding = false;
    defer decode.isolate_decoding = true;
    const back = try decode.decode(t.allocator, png);
    defer back.deinit(t.allocator);
    try t.expectEqual(@as(usize, 4), back.width);
    try t.expectEqual(@as(usize, 3), back.height);
    try t.expectEqualSlices(u8, &px, back.rgba);
}

test "encode: opaque pictures as RGB, and bad sizes refused" {
    const t = std.testing;
    const px = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255 };
    try t.expect(isOpaque(&px));
    const png = try encode(t.allocator, &px, 2, 1, &.{}, true);
    defer t.allocator.free(png);
    try t.expectEqual(@as(u8, 2), png[25]); // colour type RGB
    // The three channels of each pixel come back as they went in.
    const decode = @import("decode.zig");
    decode.isolate_decoding = false;
    defer decode.isolate_decoding = true;
    const back = try decode.decode(t.allocator, png);
    defer back.deinit(t.allocator);
    try t.expectEqualSlices(u8, &px, back.rgba);
    try t.expectError(error.InvalidSize, encode(t.allocator, &px, 3, 1, &.{}, false));
    try t.expectError(error.InvalidSize, encode(t.allocator, &px, 0, 1, &.{}, false));
    try t.expect(!isOpaque(&.{ 0, 0, 0, 254 }));
}
