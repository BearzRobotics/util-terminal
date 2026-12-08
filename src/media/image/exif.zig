// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! EXIF metadata (camera, lens, time, exposure, orientation, GPS, resolution)
//! read from the TIFF structure inside JPEG, PNG and WebP files.
//!
//! Layout: CIPA DC-008 (EXIF 2.32) and TIFF 6.0: a byte-order mark and an
//! offset to the first image file directory (IFD); each IFD is a 16-bit count
//! followed by 12-byte entries (tag, type, count, value-or-offset). Where it
//! is stored: JPEG APP1 segment starting `Exif\0\0`; PNG `eXIf` chunk; WebP
//! `EXIF` chunk.
//!
//! The data is untrusted. Every read is bounds-checked, only the three IFDs
//! that matter are visited (no pointer chains are followed), and strings
//! borrow from the input, which must outlive the result.

const std = @import("std");
const Io = std.Io;
const Format = @import("format.zig").Format;
const info = @import("info.zig");
const json = @import("util_core").json;

pub const Rational = struct {
    num: u32,
    den: u32,

    pub fn value(r: Rational) ?f64 {
        if (r.den == 0) return null;
        return @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den));
    }
};

pub const Gps = struct {
    /// Degrees, negative south.
    latitude: f64,
    /// Degrees, negative west.
    longitude: f64,
    /// Metres above sea level, negative below.
    altitude: ?f64 = null,
};

pub const Exif = struct {
    make: ?[]const u8 = null,
    model: ?[]const u8 = null,
    lens_model: ?[]const u8 = null,
    software: ?[]const u8 = null,
    /// `YYYY:MM:DD HH:MM:SS`, as stored (local time of the camera).
    date_taken: ?[]const u8 = null,
    /// 1 to 8 (1 = upright); see the EXIF specification.
    orientation: ?u16 = null,
    /// Exposure time in seconds.
    exposure_time: ?f64 = null,
    f_number: ?f64 = null,
    iso: ?u32 = null,
    /// Millimetres.
    focal_length: ?f64 = null,
    x_resolution: ?f64 = null,
    y_resolution: ?f64 = null,
    /// 2 = inches, 3 = centimetres.
    resolution_unit: ?u16 = null,
    gps: ?Gps = null,

    fn isEmpty(x: Exif) bool {
        const empty: Exif = .{};
        return std.meta.eql(x, empty);
    }
};

/// The EXIF block of an image file of `format`, or null. The result borrows
/// from `data`.
pub fn read(data: []const u8, format: Format) ?Exif {
    const tiff = switch (format) {
        .jpeg => locateJpeg(data),
        .png => locatePng(data),
        .webp => locateWebp(data),
        else => null,
    } orelse return null;
    return parse(tiff);
}

fn be16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}
fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}
fn le32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

fn locateJpeg(b: []const u8) ?[]const u8 {
    var i: usize = 2;
    while (i + 4 <= b.len) {
        if (b[i] != 0xFF) return null;
        const marker = b[i + 1];
        if (marker == 0xFF) {
            i += 1;
            continue;
        }
        if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            i += 2;
            continue;
        }
        if (marker == 0xDA or marker == 0xD9) return null; // image data: no more headers
        const seg = be16(b, i + 2);
        if (seg < 2) return null;
        const end = i + 2 + @as(usize, seg);
        if (end > b.len) return null;
        if (marker == 0xE1 and seg >= 8 and std.mem.eql(u8, b[i + 4 .. i + 10], "Exif\x00\x00")) return b[i + 10 .. end];
        i = end;
    }
    return null;
}

fn locatePng(b: []const u8) ?[]const u8 {
    var i: usize = 8;
    while (i + 12 <= b.len) {
        const len = be32(b, i);
        const kind = b[i + 4 .. i + 8];
        const start = i + 8;
        if (len > b.len - start) return null;
        const end = start + len;
        if (std.mem.eql(u8, kind, "eXIf")) return b[start..end];
        if (std.mem.eql(u8, kind, "IEND")) return null;
        i = end + 4; // CRC
    }
    return null;
}

fn locateWebp(b: []const u8) ?[]const u8 {
    var i: usize = 12;
    while (i + 8 <= b.len) {
        const kind = b[i .. i + 4];
        const size = le32(b, i + 4);
        const start = i + 8;
        if (size > b.len - start) return null;
        const end = start + size;
        if (std.mem.eql(u8, kind, "EXIF")) {
            const payload = b[start..end];
            return if (std.mem.startsWith(u8, payload, "Exif\x00\x00")) payload[6..] else payload;
        }
        i = end + (size & 1); // chunks are padded to even length
    }
    return null;
}

const Tiff = struct {
    b: []const u8,
    big: bool,

    const Entry = struct {
        tag: u16,
        typ: u16,
        count: u32,
        /// Offset of the value bytes within the TIFF block.
        at: usize,
    };

    fn u16at(t: Tiff, off: usize) ?u16 {
        if (off > t.b.len or t.b.len - off < 2) return null;
        return std.mem.readInt(u16, t.b[off..][0..2], if (t.big) .big else .little);
    }
    fn u32at(t: Tiff, off: usize) ?u32 {
        if (off > t.b.len or t.b.len - off < 4) return null;
        return std.mem.readInt(u32, t.b[off..][0..4], if (t.big) .big else .little);
    }

    fn typeSize(typ: u16) usize {
        return switch (typ) {
            1, 2, 6, 7 => 1,
            3, 8 => 2,
            4, 9, 11 => 4,
            5, 10, 12 => 8,
            else => 0,
        };
    }

    /// Find `tag` in the IFD at `ifd`. Null if absent or malformed.
    fn find(t: Tiff, ifd: usize, tag: u16) ?Entry {
        const n = t.u16at(ifd) orelse return null;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const e = ifd + 2 + i * 12;
            if (t.b.len < e or t.b.len - e < 12) return null;
            if (t.u16at(e).? != tag) continue;
            const typ = t.u16at(e + 2).?;
            const count = t.u32at(e + 4).?;
            const size = typeSize(typ);
            if (size == 0) return null;
            const total = std.math.mul(usize, size, count) catch return null;
            const at: usize = if (total <= 4) e + 8 else t.u32at(e + 8).?;
            if (at > t.b.len or t.b.len - at < total) return null;
            return .{ .tag = tag, .typ = typ, .count = count, .at = at };
        }
        return null;
    }

    fn string(t: Tiff, ifd: usize, tag: u16) ?[]const u8 {
        const e = t.find(ifd, tag) orelse return null;
        if (e.typ != 2) return null;
        var s = t.b[e.at..][0..e.count];
        if (std.mem.indexOfScalar(u8, s, 0)) |nul| s = s[0..nul];
        s = std.mem.trim(u8, s, " ");
        return if (s.len == 0) null else s;
    }

    /// First value of a SHORT or LONG entry.
    fn uint(t: Tiff, ifd: usize, tag: u16) ?u32 {
        const e = t.find(ifd, tag) orelse return null;
        if (e.count == 0) return null;
        return switch (e.typ) {
            3 => if (t.u16at(e.at)) |v| @as(u32, v) else null,
            4 => t.u32at(e.at),
            else => null,
        };
    }

    fn rational(t: Tiff, e: Entry, index: u32) ?Rational {
        if (e.typ != 5 or index >= e.count) return null;
        const at = e.at + @as(usize, index) * 8;
        return .{ .num = t.u32at(at) orelse return null, .den = t.u32at(at + 4) orelse return null };
    }

    fn rationalAt(t: Tiff, ifd: usize, tag: u16) ?Rational {
        return t.rational(t.find(ifd, tag) orelse return null, 0);
    }

    fn float(t: Tiff, ifd: usize, tag: u16) ?f64 {
        const r = t.rationalAt(ifd, tag) orelse return null;
        return r.value();
    }

    /// Degrees, minutes and seconds (three rationals) as decimal degrees.
    fn degrees(t: Tiff, ifd: usize, tag: u16) ?f64 {
        const e = t.find(ifd, tag) orelse return null;
        if (e.count != 3) return null;
        const d = (t.rational(e, 0) orelse return null).value() orelse return null;
        const m = (t.rational(e, 1) orelse return null).value() orelse return null;
        const s = (t.rational(e, 2) orelse return null).value() orelse return null;
        return d + m / 60.0 + s / 3600.0;
    }
};

/// Parse a TIFF block (the part after `Exif\0\0`).
pub fn parse(tiff: []const u8) ?Exif {
    if (tiff.len < 8) return null;
    const big = std.mem.eql(u8, tiff[0..2], "MM");
    if (!big and !std.mem.eql(u8, tiff[0..2], "II")) return null;
    const t: Tiff = .{ .b = tiff, .big = big };
    if ((t.u16at(2) orelse return null) != 42) return null;
    const ifd0: usize = t.u32at(4) orelse return null;

    var x: Exif = .{};
    x.make = t.string(ifd0, 0x010F);
    x.model = t.string(ifd0, 0x0110);
    x.software = t.string(ifd0, 0x0131);
    if (t.uint(ifd0, 0x0112)) |o| if (o >= 1 and o <= 8) {
        x.orientation = @intCast(o);
    };
    x.x_resolution = t.float(ifd0, 0x011A);
    x.y_resolution = t.float(ifd0, 0x011B);
    if (t.uint(ifd0, 0x0128)) |u| x.resolution_unit = @intCast(@min(u, 0xFFFF));

    if (t.uint(ifd0, 0x8769)) |p| {
        const ex: usize = p;
        x.date_taken = t.string(ex, 0x9003);
        x.lens_model = t.string(ex, 0xA434);
        x.exposure_time = t.float(ex, 0x829A);
        x.f_number = t.float(ex, 0x829D);
        x.focal_length = t.float(ex, 0x920A);
        x.iso = t.uint(ex, 0x8827);
    }
    if (t.uint(ifd0, 0x8825)) |p| x.gps = gps(t, p);
    return if (x.isEmpty()) null else x;
}

fn gps(t: Tiff, ifd: usize) ?Gps {
    var lat = t.degrees(ifd, 0x0002) orelse return null;
    var lon = t.degrees(ifd, 0x0004) orelse return null;
    if (t.string(ifd, 0x0001)) |r| if (r[0] == 'S') {
        lat = -lat;
    };
    if (t.string(ifd, 0x0003)) |r| if (r[0] == 'W') {
        lon = -lon;
    };
    if (lat < -90 or lat > 90 or lon < -180 or lon > 180 or std.math.isNan(lat) or std.math.isNan(lon)) return null;
    var alt = t.float(ifd, 0x0006);
    if (alt != null) if (t.find(ifd, 0x0005)) |e| if (e.typ == 1 and e.count == 1 and t.b[e.at] == 1) {
        alt = -alt.?;
    };
    return .{ .latitude = lat, .longitude = lon, .altitude = alt };
}

fn orientationName(o: u16) []const u8 {
    return switch (o) {
        1 => "upright",
        2 => "mirrored",
        3 => "rotated 180",
        4 => "mirrored vertically",
        5 => "mirrored, rotated 270",
        6 => "rotated 90 clockwise",
        7 => "mirrored, rotated 90",
        else => "rotated 270 clockwise",
    };
}

/// Text lines for the EXIF fields that are present (one `name: value` each).
pub fn writeText(w: *Io.Writer, x: Exif) Io.Writer.Error!void {
    if (x.make != null or x.model != null) {
        try w.writeAll("camera:      ");
        if (x.make) |m| try info.writeSafe(w, m);
        if (x.make != null and x.model != null) try w.writeByte(' ');
        if (x.model) |m| try info.writeSafe(w, m);
        try w.writeByte('\n');
    }
    if (x.lens_model) |l| {
        try w.writeAll("lens:        ");
        try info.writeSafe(w, l);
        try w.writeByte('\n');
    }
    if (x.date_taken) |d| {
        try w.writeAll("taken:       ");
        try info.writeSafe(w, d);
        try w.writeByte('\n');
    }
    if (x.exposure_time) |v| if (v > 0) {
        if (v < 0.5) {
            try w.print("exposure:    1/{d:.0} s\n", .{@round(1.0 / v)});
        } else try w.print("exposure:    {d:.1} s\n", .{v});
    };
    if (x.f_number) |f| try w.print("aperture:    f/{d:.1}\n", .{f});
    if (x.iso) |i| try w.print("iso:         {d}\n", .{i});
    if (x.focal_length) |f| try w.print("focal:       {d:.1} mm\n", .{f});
    if (x.orientation) |o| try w.print("orientation: {d} ({s})\n", .{ o, orientationName(o) });
    if (x.gps) |g| {
        try w.print("gps:         {d:.5}, {d:.5}", .{ g.latitude, g.longitude });
        if (g.altitude) |a| try w.print(", {d:.0} m", .{a});
        try w.writeByte('\n');
    }
    if (x.software) |s| {
        try w.writeAll("software:    ");
        try info.writeSafe(w, s);
        try w.writeByte('\n');
    }
    if (x.x_resolution != null and x.y_resolution != null) {
        const unit: []const u8 = switch (x.resolution_unit orelse 2) {
            3 => "dots/cm",
            else => "dpi",
        };
        try w.print("resolution:  {d:.0} x {d:.0} {s}\n", .{ x.x_resolution.?, x.y_resolution.?, unit });
    }
}

fn optString(w: *Io.Writer, s: ?[]const u8) Io.Writer.Error!void {
    try json.writeOptString(w, s);
}

fn optNumber(w: *Io.Writer, v: anytype) Io.Writer.Error!void {
    if (v) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
}

/// The EXIF object for JSON output (`null` when there is none).
pub fn writeJson(w: *Io.Writer, x: ?Exif) Io.Writer.Error!void {
    const e = x orelse return w.writeAll("null");
    try w.writeAll("{\"make\":");
    try optString(w, e.make);
    try w.writeAll(",\"model\":");
    try optString(w, e.model);
    try w.writeAll(",\"lens\":");
    try optString(w, e.lens_model);
    try w.writeAll(",\"software\":");
    try optString(w, e.software);
    try w.writeAll(",\"taken\":");
    try optString(w, e.date_taken);
    try w.writeAll(",\"orientation\":");
    try optNumber(w, e.orientation);
    try w.writeAll(",\"exposure_seconds\":");
    try optNumber(w, e.exposure_time);
    try w.writeAll(",\"f_number\":");
    try optNumber(w, e.f_number);
    try w.writeAll(",\"iso\":");
    try optNumber(w, e.iso);
    try w.writeAll(",\"focal_length_mm\":");
    try optNumber(w, e.focal_length);
    try w.writeAll(",\"x_resolution\":");
    try optNumber(w, e.x_resolution);
    try w.writeAll(",\"y_resolution\":");
    try optNumber(w, e.y_resolution);
    try w.writeAll(",\"resolution_unit\":");
    try optNumber(w, e.resolution_unit);
    try w.writeAll(",\"gps\":");
    if (e.gps) |g| {
        try w.print("{{\"latitude\":{d},\"longitude\":{d},\"altitude\":", .{ g.latitude, g.longitude });
        try optNumber(w, g.altitude);
        try w.writeByte('}');
    } else try w.writeAll("null");
    try w.writeByte('}');
}

// ---- tests ----

fn put16(b: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], v, .little);
}
fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .little);
}
fn entry(b: []u8, at: usize, tag: u16, typ: u16, count: u32, value: u32) void {
    put16(b, at, tag);
    put16(b, at + 2, typ);
    put32(b, at + 4, count);
    put32(b, at + 8, value);
}

/// A little-endian TIFF block with camera, orientation, exposure data and GPS.
fn sampleTiff(b: *[400]u8) []const u8 {
    b.* = @splat(0);
    @memcpy(b[0..8], "II\x2a\x00\x08\x00\x00\x00");
    // IFD0 at 8: make, orientation, Exif IFD, GPS IFD.
    put16(b, 8, 4);
    entry(b, 10, 0x010F, 2, 6, 100);
    entry(b, 22, 0x0112, 3, 1, 6);
    entry(b, 34, 0x8769, 4, 1, 120);
    entry(b, 46, 0x8825, 4, 1, 200);
    @memcpy(b[100..106], "Canon\x00");
    // Exif IFD at 120: ISO, exposure time (1/250), date taken.
    put16(b, 120, 3);
    entry(b, 122, 0x8827, 3, 1, 400);
    entry(b, 134, 0x829A, 5, 1, 160);
    entry(b, 146, 0x9003, 2, 20, 170);
    put32(b, 160, 1);
    put32(b, 164, 250);
    @memcpy(b[170..190], "2024:05:06 07:08:09\x00");
    // GPS IFD at 200: 47 36 21.6 N, 122 19 59.52 W.
    put16(b, 200, 4);
    entry(b, 202, 0x0001, 2, 2, 'N');
    entry(b, 214, 0x0002, 5, 3, 260);
    entry(b, 226, 0x0003, 2, 2, 'W');
    entry(b, 238, 0x0004, 5, 3, 300);
    const lat = [_]u32{ 47, 1, 36, 1, 216, 10 };
    const lon = [_]u32{ 122, 1, 19, 1, 5952, 100 };
    for (lat, 0..) |v, i| put32(b, 260 + i * 4, v);
    for (lon, 0..) |v, i| put32(b, 300 + i * 4, v);
    return b[0..340];
}

test "parse: camera, orientation, exposure, date and GPS" {
    const t = std.testing;
    var buf: [400]u8 = undefined;
    const x = parse(sampleTiff(&buf)).?;
    try t.expectEqualStrings("Canon", x.make.?);
    try t.expectEqual(@as(?u16, 6), x.orientation);
    try t.expectEqual(@as(?u32, 400), x.iso);
    try t.expectApproxEqAbs(@as(f64, 1.0 / 250.0), x.exposure_time.?, 1e-12);
    try t.expectEqualStrings("2024:05:06 07:08:09", x.date_taken.?);
    try t.expectApproxEqAbs(@as(f64, 47.606), x.gps.?.latitude, 1e-6);
    try t.expectApproxEqAbs(@as(f64, -122.33320), x.gps.?.longitude, 1e-4);
}

test "parse: big-endian" {
    const t = std.testing;
    // "MM", 42, IFD0 at 8 with one entry: orientation (SHORT) = 3.
    const b = "MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x03\x00\x00\x00\x00\x00\x00";
    try t.expectEqual(@as(?u16, 3), parse(b).?.orientation);
}

test "parse: rejects bad headers and out-of-range values" {
    const t = std.testing;
    try t.expect(parse("") == null);
    try t.expect(parse("XX\x2a\x00\x08\x00\x00\x00") == null);
    try t.expect(parse("II\x2b\x00\x08\x00\x00\x00") == null);
    var buf: [400]u8 = undefined;
    _ = sampleTiff(&buf);
    put16(&buf, 24, 9); // orientation 9 is not defined
    try t.expect(parse(buf[0..340]).?.orientation == null);
    var buf2: [400]u8 = undefined;
    _ = sampleTiff(&buf2);
    put32(&buf2, 260, 200); // latitude 200 degrees
    try t.expect(parse(buf2[0..340]).?.gps == null);
}

test "parse: a count that overflows or points outside is ignored" {
    const t = std.testing;
    var buf: [400]u8 = undefined;
    _ = sampleTiff(&buf);
    put32(&buf, 14, 0xFFFFFFFF); // make: count far beyond the block
    put32(&buf, 18, 100);
    const x = parse(buf[0..340]).?;
    try t.expect(x.make == null);
    try t.expectEqual(@as(?u16, 6), x.orientation); // the rest still reads
}

test "parse: no input, however damaged, crashes" {
    var buf: [400]u8 = undefined;
    const good = sampleTiff(&buf);
    var cut: usize = 0;
    while (cut <= good.len) : (cut += 1) _ = parse(good[0..cut]);
    var rng = std.Random.DefaultPrng.init(1);
    var work: [340]u8 = undefined;
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        @memcpy(&work, good);
        var k: usize = 0;
        while (k < 4) : (k += 1) work[8 + rng.random().uintLessThan(usize, 332)] = rng.random().int(u8);
        _ = parse(&work);
    }
}

test "locate: JPEG APP1, PNG eXIf, WebP EXIF" {
    const t = std.testing;
    var buf: [400]u8 = undefined;
    const tiff = sampleTiff(&buf);

    var jpeg: [2 + 4 + 6 + 340 + 2]u8 = undefined;
    @memcpy(jpeg[0..2], "\xff\xd8");
    jpeg[2] = 0xFF;
    jpeg[3] = 0xE1;
    std.mem.writeInt(u16, jpeg[4..6], 2 + 6 + 340, .big);
    @memcpy(jpeg[6..12], "Exif\x00\x00");
    @memcpy(jpeg[12..352], tiff);
    @memcpy(jpeg[352..354], "\xff\xd9");
    try t.expectEqualStrings("Canon", read(&jpeg, .jpeg).?.make.?);

    var png: [8 + 8 + 340 + 4 + 12]u8 = undefined;
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[8..12], 340, .big);
    @memcpy(png[12..16], "eXIf");
    @memcpy(png[16..356], tiff);
    @memcpy(png[356..360], "\x00\x00\x00\x00");
    std.mem.writeInt(u32, png[360..364], 0, .big);
    @memcpy(png[364..368], "IEND");
    @memcpy(png[368..372], "\x00\x00\x00\x00");
    try t.expectEqualStrings("Canon", read(&png, .png).?.make.?);

    var webp: [12 + 8 + 340]u8 = undefined;
    @memcpy(webp[0..4], "RIFF");
    @memcpy(webp[8..12], "WEBP");
    @memcpy(webp[12..16], "EXIF");
    std.mem.writeInt(u32, webp[16..20], 340, .little);
    @memcpy(webp[20..360], tiff);
    try t.expectEqualStrings("Canon", read(&webp, .webp).?.make.?);

    try t.expect(read("GIF89a", .gif) == null);
    try t.expect(read(jpeg[0..20], .jpeg) == null); // truncated segment
}

test "text and json output" {
    const t = std.testing;
    var buf: [400]u8 = undefined;
    const x = parse(sampleTiff(&buf)).?;
    var out: [1024]u8 = undefined;
    var w = Io.Writer.fixed(&out);
    try writeText(&w, x);
    const text = w.buffered();
    try t.expect(std.mem.indexOf(u8, text, "camera:      Canon\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "exposure:    1/250 s\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "iso:         400\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "orientation: 6 (rotated 90 clockwise)\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "gps:         47.60600, -122.33320\n") != null);

    w = Io.Writer.fixed(&out);
    try writeJson(&w, x);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "\"make\":\"Canon\"") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "\"lens\":null") != null);
    w = Io.Writer.fixed(&out);
    try writeJson(&w, null);
    try t.expectEqualStrings("null", w.buffered());
}

test "control bytes in metadata strings are not printed raw" {
    const t = std.testing;
    var out: [128]u8 = undefined;
    var w = Io.Writer.fixed(&out);
    try writeText(&w, .{ .make = "A\x1b[2J" });
    try t.expectEqualStrings("camera:      A?[2J\n", w.buffered());
}
