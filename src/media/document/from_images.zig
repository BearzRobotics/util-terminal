// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A new PDF with one picture on each page, written with pdf-zig. A JPEG file
//! is stored as it is (its EXIF orientation is applied on the page, not by
//! encoding it again); other pictures are decoded and stored losslessly.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const format = @import("../image/format.zig");
const exif = @import("../image/exif.zig");
const load = @import("../image/load.zig");

/// Largest side of a page, in points (the limit PDF readers expect).
const max_side: f64 = 14400;

pub const Error = load.Error || error{ Truncated, DocumentTooBig };

/// A line for a warning.
pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.Truncated => "the JPEG data ends early",
        error.DocumentTooBig => "makes the document larger than 1 GiB",
        else => |other| load.describe(other),
    };
}

/// How a stored picture of `w` by `h` is mapped onto its page for an EXIF
/// orientation, both with y running down.
fn turn(orientation: u16, w: f64, h: f64) pdf.display.Matrix {
    return switch (orientation) {
        2 => .{ .a = -1, .e = w },
        3 => .{ .a = -1, .d = -1, .e = w, .f = h },
        4 => .{ .d = -1, .f = h },
        5 => .{ .a = 0, .b = 1, .c = 1, .d = 0 },
        6 => .{ .a = 0, .b = 1, .c = -1, .d = 0, .e = h },
        7 => .{ .a = 0, .b = -1, .c = -1, .d = 0, .e = h, .f = w },
        8 => .{ .a = 0, .b = -1, .c = 1, .d = 0, .f = w },
        else => .identity,
    };
}

fn place(gpa: Allocator, builder: *pdf.compose.Builder, picture: *const pdf.draw.Image, orientation: u16, dpi: u32) Error!void {
    const pw: f64 = @floatFromInt(picture.width);
    const ph: f64 = @floatFromInt(picture.height);
    var scale = 72.0 / @as(f64, @floatFromInt(dpi));
    scale = @min(scale, max_side / @max(pw, ph));
    const w = pw * scale;
    const h = ph * scale;
    const sideways = orientation >= 5 and orientation <= 8;
    var canvas = pdf.draw.Canvas.init(gpa, if (sideways) h else w, if (sideways) w else h) catch |e| return mapped(e);
    defer canvas.deinit();
    canvas.transform(turn(orientation, w, h)) catch |e| return mapped(e);
    canvas.image(picture, 0, 0, w, h) catch |e| return mapped(e);
    builder.addPage(&canvas) catch |e| return mapped(e);
}

fn mapped(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge, error.TooManyObjects => error.DocumentTooBig,
        else => error.Unsupported,
    };
}

/// Add the image file held in `data` as one page, `dpi` pixels to the inch.
pub fn addPage(gpa: Allocator, builder: *pdf.compose.Builder, data: []const u8, dpi: u32) Error!void {
    const kind = format.sniff(data) orelse return error.NotAnImage;
    if (kind == .jpeg) {
        if (std.mem.lastIndexOf(u8, data, "\xff\xd9") == null) return error.Truncated;
        // CMYK and 12-bit files are not taken as they are: decode those.
        if (pdf.draw.Image.fromJpeg(gpa, data)) |taken| {
            var picture = taken;
            defer picture.deinit();
            const orientation = if (exif.read(data, kind)) |x| x.orientation orelse 1 else 1;
            return place(gpa, builder, &picture, orientation, dpi);
        } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    }

    const loaded = try load.fromBytes(gpa, data);
    defer loaded.pixels.deinit(gpa);
    const rgba = loaded.pixels.rgba;
    const count = loaded.pixels.width * loaded.pixels.height;
    const rgb = try gpa.alloc(u8, count * 3);
    defer gpa.free(rgb);
    const alpha = try gpa.alloc(u8, count);
    defer gpa.free(alpha);
    var solid = true;
    for (0..count) |i| {
        @memcpy(rgb[i * 3 ..][0..3], rgba[i * 4 ..][0..3]);
        alpha[i] = rgba[i * 4 + 3];
        if (alpha[i] != 255) solid = false;
    }
    var picture = pdf.draw.Image.fromPixels(gpa, .{
        .width = @intCast(loaded.pixels.width),
        .height = @intCast(loaded.pixels.height),
        .format = .rgb,
        .samples = rgb,
        .alpha = if (solid) null else alpha,
    }) catch |e| return mapped(e);
    defer picture.deinit();
    // Already upright.
    return place(gpa, builder, &picture, 1, dpi);
}

test "every orientation keeps the picture on its page" {
    const t = std.testing;
    const w = 30;
    const h = 20;
    for (1..9) |o| {
        const m = turn(@intCast(o), w, h);
        const pw: f64 = if (o >= 5) h else w;
        const ph: f64 = if (o >= 5) w else h;
        for ([_][2]f64{ .{ 0, 0 }, .{ w, 0 }, .{ 0, h }, .{ w, h } }) |p| {
            const x = m.a * p[0] + m.c * p[1] + m.e;
            const y = m.b * p[0] + m.d * p[1] + m.f;
            try t.expect(x >= 0 and x <= pw and y >= 0 and y <= ph);
        }
    }
    // Where the stored top left, top right and bottom left corners land, by
    // the EXIF table (y runs down). Mirror pairs differ in these.
    const expected = [8][3][2]f64{
        .{ .{ 0, 0 }, .{ w, 0 }, .{ 0, h } }, // 1: as stored
        .{ .{ w, 0 }, .{ 0, 0 }, .{ w, h } }, // 2: mirrored left to right
        .{ .{ w, h }, .{ 0, h }, .{ w, 0 } }, // 3: upside down
        .{ .{ 0, h }, .{ w, h }, .{ 0, 0 } }, // 4: mirrored top to bottom
        .{ .{ 0, 0 }, .{ 0, w }, .{ h, 0 } }, // 5: transposed
        .{ .{ h, 0 }, .{ h, w }, .{ 0, 0 } }, // 6: a quarter clockwise
        .{ .{ h, w }, .{ h, 0 }, .{ 0, w } }, // 7: transversed
        .{ .{ 0, w }, .{ 0, 0 }, .{ h, w } }, // 8: a quarter counter-clockwise
    };
    for (expected, 1..) |corners, o| {
        const m = turn(@intCast(o), w, h);
        for ([_][2]f64{ .{ 0, 0 }, .{ w, 0 }, .{ 0, h } }, corners) |p, want| {
            try t.expectEqual(want[0], m.a * p[0] + m.c * p[1] + m.e);
            try t.expectEqual(want[1], m.b * p[0] + m.d * p[1] + m.f);
        }
    }
}

test "a picture becomes a page of its size" {
    const t = std.testing;
    var builder = pdf.compose.Builder.init(t.allocator, .{});
    defer builder.deinit();
    try addPage(t.allocator, &builder, format.sample_png, 72);
    try t.expectError(error.NotAnImage, addPage(t.allocator, &builder, "not a picture at all", 72));
    try t.expectError(error.Truncated, addPage(t.allocator, &builder, "\xff\xd8\xff\xe0 cut", 72));
    try t.expectEqual(@as(usize, 1), builder.pageCount());
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try builder.write(&out.writer);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var doc = try pdf.Document.open(arena.allocator(), out.written(), .{});
    const list = try pdf.pages.PageList.build(&doc);
    try t.expectEqual(@as(usize, 1), list.entries.len);
}
