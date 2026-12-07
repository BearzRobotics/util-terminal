// SPDX-License-Identifier: GPL-2.0-or-later
//! A picture of lines of text set in a TrueType font: outlines read by
//! pdfrender's TrueType reader, filled on its canvas. No kerning or shaping.

const std = @import("std");
const Allocator = std.mem.Allocator;
const truetype = @import("truetype");
const canvas = @import("canvas");

pub const Error = error{ BadFont, Unsupported, OutOfMemory };

pub const Picture = struct {
    width: u32,
    height: u32,
    rgba: []u8,

    pub fn deinit(p: Picture, gpa: Allocator) void {
        gpa.free(p.rgba);
    }
};

const max_width = 3000;
const max_height = 3000;

const Sink = struct {
    cr: *canvas.Context,
    x: f64,
    baseline: f64,
    scale: f64,
    at: [2]f64 = .{ 0, 0 },

    fn place(s: Sink, x: f64, y: f64) [2]f64 {
        return .{ s.x + x * s.scale, s.baseline - y * s.scale };
    }
    pub fn moveTo(s: *Sink, x: f64, y: f64) void {
        s.at = s.place(x, y);
        s.cr.moveTo(s.at[0], s.at[1]);
    }
    pub fn lineTo(s: *Sink, x: f64, y: f64) void {
        s.at = s.place(x, y);
        s.cr.lineTo(s.at[0], s.at[1]);
    }
    pub fn quadTo(s: *Sink, cx: f64, cy: f64, x: f64, y: f64) void {
        const c = s.place(cx, cy);
        const end = s.place(x, y);
        // The same curve as a cubic.
        s.cr.curveTo(
            s.at[0] + (c[0] - s.at[0]) * 2.0 / 3.0,
            s.at[1] + (c[1] - s.at[1]) * 2.0 / 3.0,
            end[0] + (c[0] - end[0]) * 2.0 / 3.0,
            end[1] + (c[1] - end[1]) * 2.0 / 3.0,
            end[0],
            end[1],
        );
        s.at = end;
    }
    pub fn close(s: *Sink) void {
        s.cr.closePath();
    }
};

/// Pixels `line` takes at `size` pixels to the em.
fn lineWidth(font: truetype.Font, line: []const u8, scale: f64) f64 {
    var w: f64 = 0;
    var it = (std.unicode.Utf8View.init(line) catch return 0).iterator();
    while (it.nextCodepoint()) |cp| {
        w += @as(f64, @floatFromInt(font.advance(font.glyphForUnicode(cp) orelse 0))) * scale;
    }
    return w;
}

/// Black on white. `lines` must be UTF-8; characters the font lacks show as
/// its missing-glyph box.
pub fn draw(gpa: Allocator, data: []const u8, lines: []const []const u8, size: u32) Error!Picture {
    const font = truetype.Font.parse(data) catch |e| return e;
    const em: f64 = @floatFromInt(size);
    const scale = em / @as(f64, @floatFromInt(font.units_per_em));
    const margin = @round(em / 2);
    // The font's own line height, kept within reason.
    var ascent = @as(f64, @floatFromInt(font.ascender)) * scale;
    var descent = -@as(f64, @floatFromInt(font.descender)) * scale;
    if (!(ascent > 0.5 * em and ascent < 2 * em)) ascent = 0.9 * em;
    if (!(descent >= 0 and descent < em)) descent = 0.3 * em;
    const line_height = @ceil((ascent + descent) * 1.1);

    var widest: f64 = 1;
    for (lines) |line| widest = @max(widest, lineWidth(font, line, scale));
    const width: u32 = @intFromFloat(@min(max_width, @ceil(widest + 2 * margin)));
    const height: u32 = @intFromFloat(@min(max_height, line_height * @as(f64, @floatFromInt(lines.len)) + 2 * margin));

    const surface = canvas.Surface.imageCreate(.argb32, @intCast(width), @intCast(height));
    defer surface.destroy();
    if (surface.w == 0 or surface.h == 0) return error.OutOfMemory;
    const cr = canvas.Context.create(surface);
    defer cr.destroy();
    cr.setSourceRgb(1, 1, 1);
    cr.paint();
    cr.setSourceRgb(0, 0, 0);

    var baseline = margin + ascent;
    for (lines) |line| {
        var x = margin;
        var it = (std.unicode.Utf8View.init(line) catch continue).iterator();
        while (it.nextCodepoint()) |cp| {
            if (x >= max_width or baseline - ascent >= max_height) break;
            const glyph = font.glyphForUnicode(cp) orelse 0;
            var sink: Sink = .{ .cr = cr, .x = x, .baseline = baseline, .scale = scale };
            // A damaged glyph is left blank.
            font.outline(glyph, &sink) catch cr.newPath();
            cr.fill();
            x += @as(f64, @floatFromInt(font.advance(glyph))) * scale;
        }
        baseline += line_height;
    }

    const rgba = try gpa.alloc(u8, @as(usize, surface.w) * surface.h * 4);
    for (surface.pixels[0 .. surface.w * surface.h], 0..) |p, i| {
        // Painted over white, so opaque.
        rgba[4 * i ..][0..4].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), 255 };
    }
    return .{ .width = @intCast(surface.w), .height = @intCast(surface.h), .rgba = rgba };
}

test "not a font" {
    try std.testing.expectError(error.BadFont, draw(std.testing.allocator, "nothing like a font", &.{"a"}, 20));
}
