// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Common image-rendering API (ai/SPEC.md §8): choose a backend from the
//! terminal's capabilities, then render through it. Callers do not see
//! protocol details.
//!
//! Backends: Kitty graphics, iTerm2 inline images, Sixel, and pictures made
//! of characters (ANSI). With no request the best one the terminal is known to
//! have is used, ending with characters, which any terminal can show.
//! Selection never silently picks a different backend than the one asked for.

const std = @import("std");
const Io = std.Io;
const caps = @import("../../terminal/capabilities.zig");
const require = @import("../../terminal/require.zig");
const kitty = @import("kitty").graphics;
const passthrough = @import("kitty").passthrough;
const image = @import("../../media/image/format.zig");
const scale = @import("../../media/image/scale.zig");
const png_write = @import("../../media/image/png_write.zig");
const sizes = @import("../../terminal/size.zig");
pub const ansi = @import("ansi.zig");
const sixel = @import("sixel.zig");
const iterm2 = @import("iterm2.zig");

pub const Backend = enum {
    kitty,
    sixel,
    iterm2,
    ansi,

    pub fn name(b: Backend) []const u8 {
        return @tagName(b);
    }

    pub fn parse(text: []const u8) ?Backend {
        return std.meta.stringToEnum(Backend, text);
    }

    /// The protocol whose support must be present, or null for the ANSI fallback.
    pub fn protocol(b: Backend) ?require.Protocol {
        return switch (b) {
            .kitty => .kitty_graphics,
            .sixel => .sixel,
            .iterm2 => .iterm2_images,
            .ansi => null,
        };
    }
};

/// Automatic selection order: best fidelity first.
const preference = [_]Backend{ .kitty, .iterm2, .sixel, .ansi };

pub const Selection = union(enum) {
    /// Use this backend.
    backend: Backend,
    /// The terminal lacks the protocol that was asked for.
    unavailable: require.Protocol,
};

/// iTerm2 images cannot be asked about; the program's name is all there is.
fn saysIterm2(hints: caps.Hints) bool {
    const program = hints.term_program orelse return false;
    return hints.multiplexer == .none and (std.mem.eql(u8, program, "iTerm.app") or std.mem.eql(u8, program, "WezTerm"));
}

/// Pick a backend. `requested` is an explicit user choice: it is honoured or
/// refused, never replaced. With no request, the first preferred backend the
/// terminal is known to support (not merely not-known-to-lack) is used.
pub fn select(c: *const caps.Capabilities, requested: ?Backend) Selection {
    if (requested) |b| {
        // An explicit choice may proceed when the terminal was silent, but
        // never when it said no.
        if (b.protocol()) |p| if (!require.allowed(c, p, .{ .allow_unknown = true })) return .{ .unavailable = p };
        return .{ .backend = b };
    }
    for (preference) |b| {
        const usable = switch (b) {
            .kitty => require.allowed(c, .kitty_graphics, .{}),
            // A multiplexer claims Sixel whether or not the terminal behind it
            // has it, and shows a placeholder when it does not.
            .sixel => c.hints.multiplexer == .none and require.allowed(c, .sixel, .{}),
            .iterm2 => require.allowed(c, .iterm2_images, .{}) or saysIterm2(c.hints),
            .ansi => true,
        };
        if (usable) return .{ .backend = b };
    }
    unreachable;
}

/// How a full-screen program draws: it places pictures itself and does not
/// wrap them for a multiplexer.
pub const Display = struct {
    backend: Backend = .kitty,
    colors: ansi.Colors = .palette,

    pub fn of(c: *const caps.Capabilities) Display {
        var b = select(c, null).backend;
        if (b == .kitty and c.hints.multiplexer != .none) b = .ansi;
        return .{ .backend = b, .colors = colorsFor(c.hints) };
    }
};

/// The colours characters are drawn in: all of them where the environment
/// says the terminal has them, else the 256-colour palette.
pub fn colorsFor(hints: caps.Hints) ansi.Colors {
    if (hints.colorterm) |v| if (std.mem.eql(u8, v, "truecolor") or std.mem.eql(u8, v, "24bit")) return .truecolor;
    const term = hints.term orelse return .palette;
    for ([_][]const u8{ "direct", "kitty", "ghostty", "foot", "wezterm" }) |name| {
        if (std.mem.indexOf(u8, term, name) != null) return .truecolor;
    }
    return .palette;
}

pub const Image = union(enum) {
    /// An encoded file, borrowed. A backend that cannot use the container as
    /// it is returns `error.UnsupportedFormat`; the caller then decodes it.
    file: struct { data: []const u8, format: image.Format },
    /// Decoded 8-bit RGBA pixels, rows top to bottom, borrowed. Every backend
    /// can show these.
    rgba: struct { width: u32, height: u32, data: []const u8 },
    /// Pixels already made ready for a transfer method: compressed, or in a
    /// shared memory object whose name is `data` (see terminal/transfer.zig).
    prepared: struct { width: u32, height: u32, data: []const u8, opaque_rgb: bool, zlib: bool, shared_memory: bool },
};

/// Whether every pixel of RGBA data is fully opaque, so alpha need not be sent.
pub fn isOpaque(rgba: []const u8) bool {
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) if (rgba[i] != 255) return false;
    return true;
}

pub const Options = struct {
    columns: ?u32 = null,
    rows: ?u32 = null,
    /// Leave the cursor where it was instead of moving it past the image. The
    /// caller then moves the cursor itself (needed inside tmux, which does
    /// not know how tall the image is).
    keep_cursor: bool = false,
    /// Give the picture this id and have the terminal report a refusal; the
    /// caller reads the reply (see `terminal/verify/kitty_graphics.zig`).
    reply_id: ?u32 = null,
    /// Keep the picture under this id for later placement; show nothing.
    store: ?u32 = null,
    /// Wrap output for a multiplexer (see kitty-zig's passthrough).
    passthrough: passthrough.Mode = .none,

    // The rest is for the backends other than Kitty, which scale the picture
    // here. They need an allocator.
    gpa: ?std.mem.Allocator = null,
    cell_width: u32 = sizes.default_cell_width,
    cell_height: u32 = sizes.default_cell_height,
    colors: ansi.Colors = .palette,
    /// Column (from 0) that the rows of a character picture start in.
    column: u32 = 0,
};

pub const RenderError = Io.Writer.Error || error{
    /// This backend cannot show this container format without a decoder.
    UnsupportedFormat,
    InvalidImage,
    InvalidOptions,
    OutOfMemory,
};

/// Render `img` at the cursor. Does not write a trailing newline.
pub fn render(w: *Io.Writer, backend: Backend, img: Image, options: Options) RenderError!void {
    switch (backend) {
        .kitty => {
            const t: kitty.Transmit, const bytes: []const u8 = switch (img) {
                .file => |f| blk: {
                    // Kitty reads PNG itself; every other container needs decoding first.
                    if (f.format != .png) return error.UnsupportedFormat;
                    _ = image.pngSize(f.data) catch return error.InvalidImage;
                    break :blk .{ .{ .format = .png, .columns = options.columns, .rows = options.rows, .keep_cursor = options.keep_cursor, .id = options.reply_id, .report_errors = options.reply_id != null, .passthrough = options.passthrough }, f.data };
                },
                .rgba => |p| blk: {
                    const expected = std.math.mul(usize, std.math.mul(usize, p.width, p.height) catch return error.InvalidImage, 4) catch return error.InvalidImage;
                    if (p.width == 0 or p.height == 0 or p.data.len != expected) return error.InvalidImage;
                    // An opaque picture goes as RGB, a quarter less data.
                    const solid = isOpaque(p.data);
                    break :blk .{ .{ .format = if (solid) .rgb else .rgba, .drop_alpha = solid, .width = p.width, .height = p.height, .columns = options.columns, .rows = options.rows, .keep_cursor = options.keep_cursor, .id = options.reply_id, .report_errors = options.reply_id != null, .passthrough = options.passthrough }, p.data };
                },
                .prepared => |p| .{ .{ .format = if (p.opaque_rgb) .rgb else .rgba, .zlib = p.zlib, .medium = if (p.shared_memory) .shared_memory else .direct, .width = p.width, .height = p.height, .columns = options.columns, .rows = options.rows, .keep_cursor = options.keep_cursor, .id = options.reply_id, .report_errors = options.reply_id != null, .passthrough = options.passthrough }, p.data },
            };
            var send = t;
            if (options.store) |id| {
                send.action = .transmit;
                send.id = id;
            }
            kitty.writeImage(w, bytes, send) catch |e| switch (e) {
                error.InvalidTransmit => return error.InvalidOptions,
                error.WriteFailed => return error.WriteFailed,
            };
        },
        .sixel, .iterm2, .ansi => try renderScaled(w, backend, img, options),
    }
}

/// The pixel size a `width` by `height` picture is shown at: as large as the
/// sides given allow, in proportion; its own size when none is given.
pub fn shownSize(width: u32, height: u32, options: Options) scale.Size {
    var factor: ?f64 = null;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    if (options.columns) |c| factor = @as(f64, @floatFromInt(@as(u64, c) * options.cell_width)) / w;
    if (options.rows) |r| {
        const by_rows = @as(f64, @floatFromInt(@as(u64, r) * options.cell_height)) / h;
        factor = if (factor) |f| @min(f, by_rows) else by_rows;
    }
    var f = factor orelse 1;
    // Too large on either side: both shrink by the same factor.
    f = @min(f, 8192 / w, 8192 / h);
    return .{
        .width = @intFromFloat(std.math.clamp(@round(w * f), 1, 8192)),
        .height = @intFromFloat(std.math.clamp(@round(h * f), 1, 8192)),
    };
}

fn renderScaled(w: *Io.Writer, backend: Backend, img: Image, options: Options) RenderError!void {
    // These have no way to wrap their output for a multiplexer, and keep no
    // pictures for later.
    if (options.passthrough != .none or options.store != null) return error.InvalidOptions;
    const gpa = options.gpa orelse return error.InvalidOptions;
    if (backend == .iterm2) switch (img) {
        .file => |f| switch (f.format) {
            .png, .jpeg, .gif => return iterm2.write(w, f.data, .{ .columns = options.columns, .rows = options.rows }),
            else => return error.UnsupportedFormat,
        },
        else => {},
    };
    const p = switch (img) {
        .rgba => |p| p,
        .file => return error.UnsupportedFormat,
        .prepared => return error.InvalidOptions,
    };
    const expected = std.math.mul(usize, std.math.mul(usize, p.width, p.height) catch return error.InvalidImage, 4) catch return error.InvalidImage;
    if (p.width == 0 or p.height == 0 or p.data.len != expected) return error.InvalidImage;

    var shown = shownSize(p.width, p.height, options);
    if (backend == .ansi) {
        // One pixel a column and two a row, whatever the cells' own size.
        const columns = @max(1, (shown.width + options.cell_width / 2) / options.cell_width);
        const half = @max(1, options.cell_height / 2);
        shown = .{ .width = columns, .height = @max(1, (shown.height + half / 2) / half) };
    }
    var scaled: ?[]u8 = null;
    defer if (scaled) |s| gpa.free(s);
    var pixels = p.data;
    if (shown.width != p.width or shown.height != p.height) {
        scaled = scale.resize(gpa, p.data, p.width, p.height, shown.width, shown.height) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidImage,
        };
        pixels = scaled.?;
    }
    switch (backend) {
        .ansi => try ansi.write(w, pixels, shown.width, shown.height, options.colors, options.column),
        .sixel => try sixel.write(gpa, w, pixels, shown.width, shown.height),
        .iterm2 => {
            const png = png_write.encode(gpa, pixels, shown.width, shown.height, &.{}, png_write.isOpaque(pixels)) catch return error.OutOfMemory;
            defer gpa.free(png);
            try iterm2.write(w, png, .{ .columns = options.columns, .rows = options.rows });
        },
        .kitty => unreachable,
    }
}

/// Remove every image this terminal is showing.
pub fn clear(w: *Io.Writer, backend: Backend, mode: passthrough.Mode) Io.Writer.Error!void {
    switch (backend) {
        .kitty => try kitty.writeDeleteAll(w, true, mode),
        // These pictures go when the text over them is erased.
        .sixel, .iterm2, .ansi => {},
    }
}

test "auto takes the best the terminal has, ending with characters" {
    const t = std.testing;
    var c: caps.Capabilities = .{};
    try t.expectEqual(Selection{ .backend = .ansi }, select(&c, null)); // all unknown
    c.graphics.sixel = .supported;
    try t.expectEqual(Selection{ .backend = .sixel }, select(&c, null));
    c.hints.term_program = "WezTerm";
    try t.expectEqual(Selection{ .backend = .iterm2 }, select(&c, null));
    c.graphics.kitty = .verified;
    try t.expectEqual(Selection{ .backend = .kitty }, select(&c, null));
    var inside: caps.Capabilities = .{ .hints = .{ .multiplexer = .tmux } };
    inside.graphics.sixel = .supported;
    try t.expectEqual(Selection{ .backend = .ansi }, select(&inside, null));
}

test "an explicit choice is honoured, overridden only for silence" {
    const t = std.testing;
    var c: caps.Capabilities = .{};
    try t.expectEqual(Selection{ .backend = .kitty }, select(&c, .kitty)); // unknown: allowed
    c.graphics.kitty = .unsupported;
    try t.expectEqual(Selection{ .unavailable = .kitty_graphics }, select(&c, .kitty)); // refused, not replaced
    try t.expectEqual(Selection{ .backend = .ansi }, select(&c, .ansi));
}

test "pictures are scaled to the sides given, in proportion" {
    const t = std.testing;
    const cells: Options = .{ .cell_width = 10, .cell_height = 20 };
    try t.expectEqual(scale.Size{ .width = 300, .height = 200 }, shownSize(300, 200, cells));
    var o = cells;
    o.columns = 10;
    try t.expectEqual(scale.Size{ .width = 100, .height = 67 }, shownSize(300, 200, o));
    o.rows = 2;
    try t.expectEqual(scale.Size{ .width = 60, .height = 40 }, shownSize(300, 200, o));
    // A side over the limit shrinks both, so the proportions stay.
    const tall = shownSize(200, 20000, .{});
    try t.expectEqual(@as(u32, 8192), tall.height);
    try t.expectEqual(@as(u32, 82), tall.width);
}

test "a character picture covers the cells asked for" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const px: [40 * 40 * 4]u8 = @splat(255);
    try render(&out.writer, .ansi, .{ .rgba = .{ .width = 40, .height = 40, .data = &px } }, .{ .gpa = t.allocator, .columns = 4, .cell_width = 10, .cell_height = 20 });
    try t.expectEqual(@as(usize, 8), std.mem.count(u8, out.written(), "\u{2580}"));
    try t.expectError(error.InvalidOptions, render(&out.writer, .sixel, .{ .rgba = .{ .width = 40, .height = 40, .data = &px } }, .{}));
}

test "render refuses what it cannot show" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try t.expectError(error.UnsupportedFormat, render(&aw.writer, .kitty, .{ .file = .{ .data = "GIF89a", .format = .gif } }, .{}));
    try t.expectError(error.InvalidImage, render(&aw.writer, .kitty, .{ .file = .{ .data = image.png_signature ++ "junk", .format = .png } }, .{}));
    try t.expectEqual(@as(usize, 0), aw.written().len); // nothing leaked to the terminal
    const hdr = image.testPngHeader(2, 2);
    try render(&aw.writer, .kitty, .{ .file = .{ .data = &hdr, .format = .png } }, .{ .columns = 10 });
    try t.expect(std.mem.startsWith(u8, aw.written(), "\x1b_Ga=T,f=100,c=10,q=2,m=0;"));
}

test "decoded pixels are sent raw and checked against their size" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    const px = [_]u8{ 1, 2, 3, 4 };
    try render(&aw.writer, .kitty, .{ .rgba = .{ .width = 1, .height = 1, .data = &px } }, .{});
    try t.expect(std.mem.startsWith(u8, aw.written(), "\x1b_Ga=T,f=32,s=1,v=1,q=2,m=0;"));
    aw.clearRetainingCapacity();
    const solid = [_]u8{ 1, 2, 3, 255 };
    try render(&aw.writer, .kitty, .{ .rgba = .{ .width = 1, .height = 1, .data = &solid } }, .{});
    try t.expectEqualStrings("\x1b_Ga=T,f=24,s=1,v=1,q=2,m=0;AQID\x1b\\", aw.written());
    aw.clearRetainingCapacity();
    try t.expectError(error.InvalidImage, render(&aw.writer, .kitty, .{ .rgba = .{ .width = 2, .height = 1, .data = &px } }, .{}));
    try t.expectError(error.InvalidImage, render(&aw.writer, .kitty, .{ .rgba = .{ .width = 0, .height = 1, .data = "" } }, .{}));
    try t.expectEqual(@as(usize, 0), aw.written().len);
}
