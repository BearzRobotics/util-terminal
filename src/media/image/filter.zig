// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Selecting images by what their headers state (used by igrep). Pure
//! functions over `info.Info`; nothing here touches files.

const std = @import("std");
const info_mod = @import("info.zig");
const Info = info_mod.Info;
const Format = @import("format.zig").Format;
const exif_mod = @import("exif.zig");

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
    /// Case-insensitive text in the embedded colour profile name.
    icc: ?[]const u8 = null,
    /// Horizontal density in dots per inch; images without one match neither.
    min_dpi: ?u32 = null,
    max_dpi: ?u32 = null,
    /// Animation frame count, when the header gives it.
    min_frames: ?u32 = null,
    max_frames: ?u32 = null,

    // Criteria on EXIF data. An image without the data an EXIF criterion
    // needs does not match it.
    /// Case-insensitive text found in "make model".
    camera: ?[]const u8 = null,
    lens: ?[]const u8 = null,
    /// Normalised `YYYY:MM:DD HH:MM:SS` (see `parseDate`). Taken at or after.
    taken_after: ?[19]u8 = null,
    /// Taken strictly before.
    taken_before: ?[19]u8 = null,
    /// Has / lacks a GPS position.
    gps: ?bool = null,
    /// Has / lacks any EXIF data.
    has_exif: ?bool = null,
    min_iso: ?u32 = null,
    max_iso: ?u32 = null,

    /// True when a criterion needs the EXIF data (which the caller then has to
    /// read from the file).
    pub fn needsExif(f: Filter) bool {
        return f.camera != null or f.lens != null or f.taken_after != null or f.taken_before != null or
            f.gps != null or f.has_exif != null or f.min_iso != null or f.max_iso != null or f.orientation != null;
    }

    pub fn matches(f: Filter, i: Info) bool {
        return f.matchesExif(i, null);
    }

    pub fn matchesExif(f: Filter, i: Info, x: ?exif_mod.Exif) bool {
        if (!f.matchesHeader(i)) return false;
        if (f.orientation) |o| {
            // As the picture is shown: EXIF values 5 to 8 turn it a quarter.
            var shown = orientationOf(i);
            const turn = if (x) |e| e.orientation orelse 1 else 1;
            if (turn >= 5 and turn <= 8) shown = switch (shown) {
                .landscape => .portrait,
                .portrait => .landscape,
                .square => .square,
            };
            if (shown != o) return false;
        }
        if (f.has_exif) |want| if ((x != null) != want) return false;
        if (f.gps) |want| if (((x orelse return false).gps != null) != want) return false;
        if (f.camera) |text| {
            const e = x orelse return false;
            var buf: [256]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "{s} {s}", .{ e.make orelse "", e.model orelse "" }) catch return false;
            if (std.ascii.findIgnoreCase(name, text) == null) return false;
        }
        if (f.lens) |text| {
            const l = (x orelse return false).lens_model orelse return false;
            if (std.ascii.findIgnoreCase(l, text) == null) return false;
        }
        if (f.taken_after != null or f.taken_before != null) {
            const taken = normalisedDate((x orelse return false).date_taken orelse return false) orelse return false;
            if (f.taken_after) |a| if (std.mem.order(u8, &taken, &a) == .lt) return false;
            if (f.taken_before) |b| if (std.mem.order(u8, &taken, &b) != .lt) return false;
        }
        if (f.min_iso != null or f.max_iso != null) {
            const iso = (x orelse return false).iso orelse return false;
            if (f.min_iso) |v| if (iso < v) return false;
            if (f.max_iso) |v| if (iso > v) return false;
        }
        return true;
    }

    fn matchesHeader(f: Filter, i: Info) bool {
        if (f.formats) |set| if (!set.contains(i.format)) return false;
        if (f.min_width) |v| if (i.width < v) return false;
        if (f.max_width) |v| if (i.width > v) return false;
        if (f.min_height) |v| if (i.height < v) return false;
        if (f.max_height) |v| if (i.height > v) return false;
        if (f.min_pixels) |v| if (i.pixels() < v) return false;
        if (f.max_pixels) |v| if (i.pixels() > v) return false;
        if (f.alpha) |want| if (i.alpha != want) return false;
        if (f.animated) |want| if (i.animated != want) return false;
        if (f.icc) |text| {
            const name = i.icc() orelse return false;
            if (std.ascii.findIgnoreCase(name, text) == null) return false;
        }
        if (f.min_dpi != null or f.max_dpi != null) {
            const d = i.dpi_x orelse return false;
            if (f.min_dpi) |v| if (d < v) return false;
            if (f.max_dpi) |v| if (d > v) return false;
        }
        if (f.min_frames != null or f.max_frames != null) {
            const n = i.frames orelse return false;
            if (f.min_frames) |v| if (n < v) return false;
            if (f.max_frames) |v| if (n > v) return false;
        }
        return true;
    }
};

/// EXIF date text as the first 19 bytes, if it has the shape
/// `YYYY:MM:DD HH:MM:SS`; null otherwise.
fn normalisedDate(text: []const u8) ?[19]u8 {
    if (text.len < 19) return null;
    const d = text[0..19];
    for (d, 0..) |c, i| switch (i) {
        4, 7 => if (c != ':') return null,
        10 => if (c != ' ') return null,
        13, 16 => if (c != ':') return null,
        else => if (!std.ascii.isDigit(c)) return null,
    };
    return d.*;
}

/// Parse a date given by the user: `YYYY-MM-DD`, optionally followed by
/// ` HH:MM` or ` HH:MM:SS` (a `T` may replace the space). Missing time parts
/// are zero. The result has the same shape as EXIF dates, for comparison.
pub fn parseDate(text: []const u8) ?[19]u8 {
    if (text.len != 10 and text.len != 16 and text.len != 19) return null;
    var out: [19]u8 = "0000:00:00 00:00:00".*;
    if (text[4] != '-' or text[7] != '-') return null;
    for ([_]usize{ 0, 1, 2, 3, 5, 6, 8, 9 }) |i| {
        if (!std.ascii.isDigit(text[i])) return null;
    }
    @memcpy(out[0..4], text[0..4]);
    @memcpy(out[5..7], text[5..7]);
    @memcpy(out[8..10], text[8..10]);
    if (text.len > 10) {
        if (text[10] != ' ' and text[10] != 'T') return null;
        if (text[13] != ':' or !std.ascii.isDigit(text[11]) or !std.ascii.isDigit(text[12]) or !std.ascii.isDigit(text[14]) or !std.ascii.isDigit(text[15])) return null;
        @memcpy(out[11..13], text[11..13]);
        @memcpy(out[14..16], text[14..16]);
        if (text.len == 19) {
            if (text[16] != ':' or !std.ascii.isDigit(text[17]) or !std.ascii.isDigit(text[18])) return null;
            @memcpy(out[17..19], text[17..19]);
        }
    }
    const month = std.fmt.parseInt(u8, out[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, out[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u8, out[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(u8, out[14..16], 10) catch return null;
    const second = std.fmt.parseInt(u8, out[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59) return null;
    return out;
}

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
        .{ "tiff", .tiff },
        .{ "tif", .tiff },
        .{ "tga", .tga },
        .{ "pcx", .pcx },
        .{ "svg", .svg },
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
    try t.expect(parseFormats("png,aiff") == null);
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

test "parseDate accepts the documented shapes and rejects the rest" {
    const t = std.testing;
    try t.expectEqualStrings("2024:05:06 00:00:00", &parseDate("2024-05-06").?);
    try t.expectEqualStrings("2024:05:06 07:08:00", &parseDate("2024-05-06 07:08").?);
    try t.expectEqualStrings("2024:05:06 07:08:09", &parseDate("2024-05-06T07:08:09").?);
    try t.expect(parseDate("2024-13-06") == null);
    try t.expect(parseDate("2024-05-32") == null);
    try t.expect(parseDate("2024-05-06 25:00") == null);
    try t.expect(parseDate("2024/05/06") == null);
    try t.expect(parseDate("24-05-06") == null);
    try t.expect(parseDate("") == null);
}

test "EXIF criteria" {
    const t = std.testing;
    const i = sample(.jpeg, 100, 100);
    const x: exif_mod.Exif = .{ .make = "Samsung", .model = "SM-G930VL", .lens_model = "Wide 4mm", .date_taken = "2019:01:12 15:57:05", .iso = 200, .gps = .{ .latitude = 1, .longitude = 2 } };

    try t.expect((Filter{ .camera = "samsung sm" }).matchesExif(i, x));
    try t.expect(!(Filter{ .camera = "canon" }).matchesExif(i, x));
    try t.expect(!(Filter{ .camera = "canon" }).matchesExif(i, null)); // no exif: no match
    try t.expect((Filter{ .lens = "WIDE" }).matchesExif(i, x));
    try t.expect((Filter{ .gps = true }).matchesExif(i, x));
    try t.expect(!(Filter{ .gps = false }).matchesExif(i, x));
    try t.expect((Filter{ .has_exif = false }).matchesExif(i, null));
    try t.expect(!(Filter{ .has_exif = true }).matchesExif(i, null));
    try t.expect((Filter{ .min_iso = 100, .max_iso = 200 }).matchesExif(i, x));
    try t.expect(!(Filter{ .min_iso = 201 }).matchesExif(i, x));

    const after = parseDate("2019-01-12 15:57:05");
    const before = parseDate("2019-01-12 15:57:06");
    try t.expect((Filter{ .taken_after = after, .taken_before = before }).matchesExif(i, x)); // at-or-after, strictly before
    try t.expect(!(Filter{ .taken_before = after }).matchesExif(i, x));
    try t.expect(!(Filter{ .taken_after = before }).matchesExif(i, x));
    var odd = x;
    odd.date_taken = "yesterday";
    try t.expect(!(Filter{ .taken_after = after }).matchesExif(i, odd));
    try t.expect((Filter{}).needsExif() == false);
    try t.expect((Filter{ .gps = false }).needsExif());
}

test "icc, density and frame criteria" {
    const t = std.testing;
    var i: Info = .{ .format = .png, .width = 4, .height = 4, .dpi_x = 300, .frames = 3 };
    i.setIcc("Display P3");
    try t.expect((Filter{ .icc = "p3" }).matches(i));
    try t.expect(!(Filter{ .icc = "adobe" }).matches(i));
    try t.expect((Filter{ .min_dpi = 300 }).matches(i));
    try t.expect(!(Filter{ .max_dpi = 299 }).matches(i));
    try t.expect((Filter{ .min_frames = 2, .max_frames = 3 }).matches(i));
    try t.expect(!(Filter{ .min_frames = 4 }).matches(i));
    const bare: Info = .{ .format = .png, .width = 4, .height = 4 };
    try t.expect(!(Filter{ .icc = "p3" }).matches(bare));
    try t.expect(!(Filter{ .min_dpi = 1 }).matches(bare));
    try t.expect(!(Filter{ .min_frames = 1 }).matches(bare));
}
