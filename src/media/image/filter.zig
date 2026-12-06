// SPDX-License-Identifier: GPL-2.0-or-later
//! Selecting images by what their headers state (used by igrep). Pure
//! functions over `info.Info`; nothing here touches files.

const std = @import("std");
const info_mod = @import("info.zig");
const Info = info_mod.Info;
const Format = @import("format.zig").Format;

pub const Orientation = enum {
    landscape,
    portrait,
    square,

    pub fn parse(name: []const u8) ?Orientation {
        return std.meta.stringToEnum(Orientation, name);
    }
};

pub const Filter = struct {
    /// Null: any format.
    formats: ?std.EnumSet(Format) = null,
    min_width: ?u32 = null,
    max_width: ?u32 = null,
    min_height: ?u32 = null,
    max_height: ?u32 = null,
    min_pixels: ?u64 = null,
    max_pixels: ?u64 = null,
    /// Null: either. An image whose header does not say whether it has alpha
    /// matches neither `true` nor `false`.
    alpha: ?bool = null,
    orientation: ?Orientation = null,
    animated: ?bool = null,

    pub fn matches(f: Filter, i: Info) bool {
        if (f.formats) |set| if (!set.contains(i.format)) return false;
        if (f.min_width) |v| if (i.width < v) return false;
        if (f.max_width) |v| if (i.width > v) return false;
        if (f.min_height) |v| if (i.height < v) return false;
        if (f.max_height) |v| if (i.height > v) return false;
        if (f.min_pixels) |v| if (i.pixels() < v) return false;
        if (f.max_pixels) |v| if (i.pixels() > v) return false;
        if (f.alpha) |want| if (i.alpha != want) return false;
        if (f.animated) |want| if (i.animated != want) return false;
        if (f.orientation) |o| if (orientationOf(i) != o) return false;
        return true;
    }
};

pub fn orientationOf(i: Info) Orientation {
    if (i.width == i.height) return .square;
    return if (i.width > i.height) .landscape else .portrait;
}

/// Parse one format name (case-insensitive); common aliases are accepted.
pub fn parseFormat(name: []const u8) ?Format {
    var buf: [8]u8 = undefined;
    if (name.len == 0 or name.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, name);
    const table = [_]struct { []const u8, Format }{
        .{ "png", .png },
        .{ "jpeg", .jpeg },
        .{ "jpg", .jpeg },
        .{ "gif", .gif },
        .{ "bmp", .bmp },
        .{ "webp", .webp },
        .{ "qoi", .qoi },
        .{ "netpbm", .netpbm },
        .{ "pnm", .netpbm },
        .{ "pbm", .netpbm },
        .{ "pgm", .netpbm },
        .{ "ppm", .netpbm },
        .{ "pam", .netpbm },
    };
    for (table) |e| if (std.mem.eql(u8, lower, e[0])) return e[1];
    return null;
}

/// Parse a comma-separated list such as `png,jpg`; null if any name is unknown.
pub fn parseFormats(list: []const u8) ?std.EnumSet(Format) {
    var set: std.EnumSet(Format) = .empty;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |name| set.insert(parseFormat(name) orelse return null);
    return set;
}

fn sample(format: Format, w: u32, h: u32) Info {
    return .{ .format = format, .width = w, .height = h };
}

test "no criteria matches everything" {
    try std.testing.expect((Filter{}).matches(sample(.png, 1, 1)));
}

test "size limits are inclusive" {
    const t = std.testing;
    const f: Filter = .{ .min_width = 100, .max_width = 200, .min_height = 10, .max_height = 20 };
    try t.expect(f.matches(sample(.png, 100, 10)));
    try t.expect(f.matches(sample(.png, 200, 20)));
    try t.expect(!f.matches(sample(.png, 99, 10)));
    try t.expect(!f.matches(sample(.png, 201, 20)));
    try t.expect(!f.matches(sample(.png, 100, 9)));
    try t.expect(!f.matches(sample(.png, 100, 21)));
    const px: Filter = .{ .min_pixels = 4_000_000_000 };
    try t.expect(px.matches(sample(.gif, 65535, 65535))); // does not overflow 32 bits
}

test "format list" {
    const t = std.testing;
    const set = parseFormats("PNG,jpg").?;
    const f: Filter = .{ .formats = set };
    try t.expect(f.matches(sample(.png, 1, 1)));
    try t.expect(f.matches(sample(.jpeg, 1, 1)));
    try t.expect(!f.matches(sample(.gif, 1, 1)));
    try t.expect(parseFormats("png,tiff") == null);
    try t.expect(parseFormats("") == null);
    try t.expect(parseFormats("png,") == null);
    try t.expect(parseFormat("ppm").? == .netpbm);
}

test "unknown alpha matches neither alpha nor no-alpha" {
    const t = std.testing;
    var i = sample(.gif, 1, 1);
    try t.expect(!(Filter{ .alpha = true }).matches(i));
    try t.expect(!(Filter{ .alpha = false }).matches(i));
    i.alpha = true;
    try t.expect((Filter{ .alpha = true }).matches(i));
    try t.expect(!(Filter{ .alpha = false }).matches(i));
}

test "orientation" {
    const t = std.testing;
    try t.expect((Filter{ .orientation = .landscape }).matches(sample(.png, 3, 2)));
    try t.expect((Filter{ .orientation = .portrait }).matches(sample(.png, 2, 3)));
    try t.expect((Filter{ .orientation = .square }).matches(sample(.png, 2, 2)));
    try t.expect(!(Filter{ .orientation = .square }).matches(sample(.png, 2, 3)));
    try t.expect(Orientation.parse("wide") == null);
}
