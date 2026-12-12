// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! One PDF page as pixels, drawn by pdfrender-zig in a child process.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const render = @import("pdfrender");
const canvas = @import("canvas");
const imgcodec = @import("imgcodec");
const isolate = @import("isolate.zig");
const book = @import("book.zig");
const book_pages = @import("book_pages.zig");

/// Most pixels one page is drawn with; keeps the reply within
/// `isolate.max_output`.
pub const max_pixels: usize = 12 << 20;

// ---- fonts for text with no embedded font ----

/// Indexed by family, bold, italic. Filled once, before any child is made.
var fonts: [12]?[]const u8 = @splat(null);

const font_dirs = [_][]const u8{
    "/usr/share/fonts/truetype/liberation2",
    "/usr/share/fonts/truetype/liberation",
    "/usr/share/fonts/liberation",
    "/usr/share/fonts/TTF",
};

fn slot(family: canvas.FontFamily, bold: bool, italic: bool) usize {
    return @as(usize, @backingInt(family)) * 4 + @as(usize, @intFromBool(bold)) * 2 + @intFromBool(italic);
}

fn font(family: canvas.FontFamily, bold: bool, italic: bool) ?[]const u8 {
    return fonts[slot(family, bold, italic)] orelse fonts[slot(family, false, false)];
}

/// Read the Liberation fonts, if installed, into `arena`, which must live as
/// long as pages are drawn. Without them such text is left out of pictures.
pub fn loadFonts(io: Io, arena: Allocator) void {
    const families = [_]struct { canvas.FontFamily, []const u8 }{ .{ .sans, "Sans" }, .{ .serif, "Serif" }, .{ .mono, "Mono" } };
    const styles = [_]struct { bool, bool, []const u8 }{ .{ false, false, "Regular" }, .{ false, true, "Italic" }, .{ true, false, "Bold" }, .{ true, true, "BoldItalic" } };
    for (families) |f| for (styles) |s| {
        for (font_dirs) |dir| {
            var buf: [256]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}/Liberation{s}-{s}.ttf", .{ dir, f[1], s[2] }) catch continue;
            fonts[slot(f[0], s[0], s[1])] = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20)) catch continue;
            break;
        }
    };
    canvas.font_loader = &font;
}

// ---- drawing ----

/// The box a page is drawn to fit, in pixels, where a height of 0 means no
/// limit; or, when `dpi` is set, the resolution it is drawn at.
pub const Bounds = struct { width: u32 = 0, height: u32 = 0, dpi: u32 = 0 };

/// Pixels per point for a page of `w` by `h` points.
pub fn scaleFor(w: f64, h: f64, bounds: Bounds) ?f64 {
    if (!(w > 0 and h > 0) or (bounds.width == 0 and bounds.dpi == 0)) return null;
    var scale = if (bounds.dpi > 0)
        @as(f64, @floatFromInt(bounds.dpi)) / 72.0
    else
        @as(f64, @floatFromInt(bounds.width)) / w;
    if (bounds.height > 0) scale = @min(scale, @as(f64, @floatFromInt(bounds.height)) / h);
    // Leave room for the rounding of each side down to whole pixels.
    scale = @min(scale, @sqrt(@as(f64, @floatFromInt(max_pixels)) / (w * h)));
    return if (scale > 0 and std.math.isFinite(scale)) scale else null;
}

const Job = struct { bytes: []const u8, password: []const u8, page: usize, bounds: Bounds };

/// Runs in the child. Writes u32 width, u32 height, then RGBA pixels.
fn work(job: Job, arena: Allocator, w: *Io.Writer) u8 {
    draw(job, arena, w) catch return 1;
    return 0;
}

fn drawBook(job: Job, arena: Allocator, w: *Io.Writer) !void {
    var sheet = try book_pages.Page.open(arena, job.bytes, job.page);
    const scale = scaleFor(book_pages.width, book_pages.height, job.bounds) orelse return error.BadSize;
    const surface, const cr = try blank(book_pages.width * scale, book_pages.height * scale);
    sheet.draw(cr, scale);
    try send(surface, w);
}

/// A white surface of about this many pixels.
fn blank(w: f64, h: f64) !struct { *canvas.Surface, *canvas.Context } {
    const surface = canvas.Surface.imageCreate(.argb32, @intFromFloat(@max(1, @floor(w))), @intFromFloat(@max(1, @floor(h))));
    if (surface.w == 0 or surface.h == 0) return error.OutOfMemory;
    const cr = canvas.Context.create(surface);
    cr.setSourceRgb(1, 1, 1);
    cr.paint();
    return .{ surface, cr };
}

fn send(surface: *canvas.Surface, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeInt(u32, @intCast(surface.w), .little);
    try w.writeInt(u32, @intCast(surface.h), .little);
    for (surface.pixels[0 .. surface.w * surface.h]) |p| {
        // Painted over white, so opaque: no un-premultiplying to do.
        try w.writeAll(&.{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), 255 });
    }
}

fn draw(job: Job, arena: Allocator, w: *Io.Writer) !void {
    if (book.looksLike(job.bytes)) return drawBook(job, arena, w);
    // This process may be lost, so images are decoded in it.
    imgcodec.isolate_decoding = false;
    const doc = try render.Document.openFromMemoryWithPassword(arena, job.bytes, job.password);
    const size = render.pageSize(doc, job.page) orelse return error.NoSuchPage;
    const scale = scaleFor(size.w, size.h, job.bounds) orelse return error.BadSize;
    const surface, const cr = try blank(size.w * scale, size.h * scale);
    var diag = render.Diag.init(arena);
    try render.renderPage(arena, doc, job.page, cr, scale, &diag);
    try send(surface, w);
}

pub const Picture = struct {
    width: u32,
    height: u32,
    rgba: []const u8,
    /// The whole reply, which `rgba` points into.
    reply: []u8,

    pub fn deinit(p: Picture, gpa: Allocator) void {
        gpa.free(p.reply);
    }
};

/// A picture made as wide and high as whole cells, so that no part of a cell
/// it covers is left to the terminal's background.
pub const Padded = struct {
    width: u32,
    height: u32,
    /// Owned by the caller; null when the picture already fills its cells.
    rgba: ?[]u8,
};

/// `rgba` (`width` x `height`) on the smallest picture of whole `cell_width` x
/// `cell_height` cells that holds it, in the top left corner, the rest in the
/// colour of the corner pixel (a page's own paper).
pub fn padToCells(gpa: Allocator, rgba: []const u8, width: u32, height: u32, cell_width: u32, cell_height: u32) Allocator.Error!Padded {
    if (cell_width == 0 or cell_height == 0 or width == 0 or height == 0) return .{ .width = width, .height = height, .rgba = null };
    const w = (width + cell_width - 1) / cell_width * cell_width;
    const h = (height + cell_height - 1) / cell_height * cell_height;
    if (w == width and h == height) return .{ .width = width, .height = height, .rgba = null };
    const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
    const paper = rgba[0..4];
    var i: usize = 0;
    while (i < out.len) : (i += 4) @memcpy(out[i..][0..4], paper);
    for (0..height) |y| @memcpy(out[y * w * 4 ..][0 .. width * 4], rgba[y * width * 4 ..][0 .. width * 4]);
    return .{ .width = w, .height = h, .rgba = out };
}

test "a picture is padded to whole cells with the colour of its corner" {
    const t = std.testing;
    const px = [_]u8{ 9, 8, 7, 255, 1, 1, 1, 255, 2, 2, 2, 255, 3, 3, 3, 255, 4, 4, 4, 255, 5, 5, 5, 255 }; // 3x2
    const p = try padToCells(t.allocator, &px, 3, 2, 4, 3);
    defer if (p.rgba) |b| t.allocator.free(b);
    try t.expectEqual(@as(u32, 4), p.width);
    try t.expectEqual(@as(u32, 3), p.height);
    const out = p.rgba.?;
    try t.expectEqualSlices(u8, px[12..24], out[16..28]); // second row, first three pixels
    try t.expectEqualSlices(u8, &.{ 9, 8, 7, 255 }, out[12..16]); // right of the first row
    try t.expectEqualSlices(u8, &.{ 9, 8, 7, 255 }, out[out.len - 4 ..]); // the new row
    const whole = try padToCells(t.allocator, &px, 3, 2, 3, 1);
    try t.expect(whole.rgba == null);
}

/// Check the child's reply; null if it is not a picture.
fn decode(reply: []u8) ?Picture {
    if (reply.len < 8) return null;
    const width = std.mem.readInt(u32, reply[0..4], .little);
    const height = std.mem.readInt(u32, reply[4..8], .little);
    const pixels = std.math.mul(usize, width, height) catch return null;
    if (width == 0 or height == 0 or pixels > max_pixels or reply.len - 8 != pixels * 4) return null;
    return .{ .width = width, .height = height, .rgba = reply[8..], .reply = reply };
}

/// Draw page `index` (from 0). Null when it cannot be drawn.
pub fn page(gpa: Allocator, bytes: []const u8, password: []const u8, index: usize, bounds: Bounds) Allocator.Error!?Picture {
    const r = try isolate.run(gpa, Job{ .bytes = bytes, .password = password, .page = index, .bounds = bounds }, work);
    if (r.status == .exited and r.status.exited == 0) {
        if (decode(r.output)) |p| return p;
    }
    gpa.free(r.output);
    return null;
}

test "scale fits the box and respects the pixel limit" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 2), scaleFor(100, 200, .{ .width = 200 }).?);
    try t.expectEqual(@as(f64, 1), scaleFor(100, 200, .{ .width = 200, .height = 200 }).?);
    const huge = scaleFor(10, 10, .{ .width = 1 << 30 }).?;
    try t.expect(huge * huge * 100 <= @as(f64, max_pixels) * 1.0001);
    try t.expectEqual(@as(f64, 2), scaleFor(100, 200, .{ .dpi = 144 }).?);
    try t.expect(scaleFor(0, 10, .{ .width = 10 }) == null);
    try t.expect(scaleFor(std.math.nan(f64), 10, .{ .width = 10 }) == null);
}

test "a reply must hold exactly the pixels it claims" {
    const t = std.testing;
    var ok = [_]u8{ 1, 0, 0, 0, 1, 0, 0, 0, 9, 9, 9, 255 };
    try t.expectEqual(@as(u32, 1), decode(&ok).?.width);
    try t.expect(decode(ok[0..11]) == null);
    var lie = [_]u8{ 255, 255, 255, 255, 255, 255, 255, 255 };
    try t.expect(decode(&lie) == null);
}
