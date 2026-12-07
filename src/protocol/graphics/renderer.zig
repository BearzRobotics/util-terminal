// SPDX-License-Identifier: GPL-2.0-or-later
//! Common image-rendering API (ai/SPEC.md §8): choose a backend from the
//! terminal's capabilities, then render through it. Callers do not see
//! protocol details.
//!
//! Implemented backends: Kitty graphics (PNG only, transmitted undecoded).
//! Sixel, iTerm2 and ANSI/Unicode are named so they can be selected and
//! refused with a precise message, but are not implemented yet. Selection
//! never silently picks a different backend than the one asked for.

const std = @import("std");
const Io = std.Io;
const caps = @import("../../terminal/capabilities.zig");
const require = @import("../../terminal/require.zig");
const kitty = @import("kitty.zig");
const passthrough = @import("../common/passthrough.zig");
const image = @import("../../media/image/format.zig");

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

    pub fn implemented(b: Backend) bool {
        return b == .kitty;
    }
};

/// Automatic selection order: best fidelity first.
const preference = [_]Backend{ .kitty, .iterm2, .sixel, .ansi };

pub const Selection = union(enum) {
    /// Use this backend.
    backend: Backend,
    /// The terminal lacks (or has not shown it has) the needed protocol.
    unavailable: require.Protocol,
    /// The terminal could do it, but this build has no implementation.
    not_implemented: Backend,
};

/// Pick a backend. `requested` is an explicit user choice: it is honoured or
/// refused, never replaced. With no request, the first preferred backend the
/// terminal is known to support (not merely not-known-to-lack) is used.
pub fn select(c: *const caps.Capabilities, requested: ?Backend) Selection {
    if (requested) |b| {
        if (!b.implemented()) return .{ .not_implemented = b };
        // An explicit choice may proceed when the terminal was silent, but
        // never when it said no.
        if (b.protocol()) |p| if (!require.allowed(c, p, .{ .allow_unknown = true })) return .{ .unavailable = p };
        return .{ .backend = b };
    }
    var skipped: ?Backend = null;
    for (preference) |b| {
        const usable = if (b.protocol()) |p| require.allowed(c, p, .{}) else true;
        if (!usable) continue;
        if (b.implemented()) return .{ .backend = b };
        if (skipped == null and b != .ansi) skipped = b;
    }
    if (skipped) |b| return .{ .not_implemented = b };
    return .{ .unavailable = .kitty_graphics };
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
    /// Wrap output for a multiplexer (see protocol/common/passthrough.zig).
    passthrough: passthrough.Mode = .none,
};

pub const RenderError = Io.Writer.Error || error{
    /// This backend cannot show this container format without a decoder.
    UnsupportedFormat,
    InvalidImage,
    InvalidOptions,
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
        .sixel, .iterm2, .ansi => unreachable, // `select` never returns these
    }
}

/// Remove every image this terminal is showing.
pub fn clear(w: *Io.Writer, backend: Backend, mode: passthrough.Mode) Io.Writer.Error!void {
    switch (backend) {
        .kitty => try kitty.writeDeleteAll(w, true, mode),
        .sixel, .iterm2, .ansi => unreachable,
    }
}

test "auto selects kitty only when the terminal is known to support it" {
    const t = std.testing;
    var c: caps.Capabilities = .{};
    try t.expectEqual(Selection{ .unavailable = .kitty_graphics }, select(&c, null)); // all unknown
    c.graphics.kitty = .verified;
    try t.expectEqual(Selection{ .backend = .kitty }, select(&c, null));
}

test "auto reports a supported but unimplemented backend precisely" {
    const t = std.testing;
    var c: caps.Capabilities = .{};
    c.graphics.kitty = .unsupported;
    c.graphics.sixel = .supported;
    try t.expectEqual(Selection{ .not_implemented = .sixel }, select(&c, null));
}

test "an explicit choice is honoured, overridden only for silence" {
    const t = std.testing;
    var c: caps.Capabilities = .{};
    try t.expectEqual(Selection{ .backend = .kitty }, select(&c, .kitty)); // unknown: allowed
    c.graphics.kitty = .unsupported;
    try t.expectEqual(Selection{ .unavailable = .kitty_graphics }, select(&c, .kitty)); // refused, not replaced
    c.graphics.sixel = .supported;
    try t.expectEqual(Selection{ .not_implemented = .sixel }, select(&c, .sixel));
    try t.expectEqual(Selection{ .not_implemented = .ansi }, select(&c, .ansi));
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
