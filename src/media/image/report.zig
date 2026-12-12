// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! How image metadata is presented: one JSON object per file, shared by every
//! command that reports it (iinfo, igrep) so their fields agree, and the text
//! block iinfo prints.

const std = @import("std");
const pipeline = @import("../../pipeline.zig");
const Io = std.Io;
const json = @import("util_core").json;
const info_mod = @import("info.zig");
const exif_mod = @import("exif.zig");
const meta_mod = @import("../meta.zig");
const Info = info_mod.Info;
const Allocator = std.mem.Allocator;
const filter_mod = @import("filter.zig");

/// What is known about one file.
pub const File = struct {
    path: []const u8,
    size: u64,
    info: Info,
    exif: ?exif_mod.Exif = null,
    /// Every metadata entry (`iinfo --all`); null leaves it out.
    meta: ?[]const meta_mod.Entry = null,
};

pub fn writeJson(w: *Io.Writer, f: File) Io.Writer.Error!void {
    const i = f.info;
    try w.writeAll("{\"file\":");
    try json.writeString(w, f.path);
    try w.writeByte(',');
    try pipeline.writePath(w, f.path);
    try w.print(",\"format\":\"{s}\",\"width\":{d},\"height\":{d},\"pixels\":{d},\"color\":", .{ i.format.name(), i.width, i.height, i.pixels() });
    try json.writeOptString(w, i.color);
    try w.writeAll(",\"bits_per_pixel\":");
    if (i.bits_per_pixel) |b| try w.print("{d}", .{b}) else try w.writeAll("null");
    try w.writeAll(",\"alpha\":");
    try info_mod.optBool(w, i.alpha);
    try w.writeAll(",\"interlaced\":");
    try info_mod.optBool(w, i.interlaced);
    try w.writeAll(",\"progressive\":");
    try info_mod.optBool(w, i.progressive);
    try w.writeAll(",\"animated\":");
    try info_mod.optBool(w, i.animated);
    try w.writeAll(",\"dpi_x\":");
    try optU32(w, i.dpi_x);
    try w.writeAll(",\"dpi_y\":");
    try optU32(w, i.dpi_y);
    try w.writeAll(",\"frames\":");
    try optU32(w, i.frames);
    try w.writeAll(",\"icc\":");
    try json.writeOptString(w, i.icc());
    try w.writeAll(",\"exif\":");
    try exif_mod.writeJson(w, f.exif);
    if (f.meta) |m| {
        try w.writeAll(",\"metadata\":");
        try meta_mod.writeJson(w, m);
    }
    try w.print(",\"file_size\":{d}}}", .{f.size});
}

fn optU32(w: *Io.Writer, v: ?u32) Io.Writer.Error!void {
    if (v) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
}

const JsonGps = struct { latitude: f64, longitude: f64, altitude: ?f64 = null };
const JsonExif = struct {
    make: ?[]const u8 = null,
    model: ?[]const u8 = null,
    lens: ?[]const u8 = null,
    software: ?[]const u8 = null,
    taken: ?[]const u8 = null,
    orientation: ?u16 = null,
    exposure_seconds: ?f64 = null,
    f_number: ?f64 = null,
    iso: ?u32 = null,
    focal_length_mm: ?f64 = null,
    x_resolution: ?f64 = null,
    y_resolution: ?f64 = null,
    resolution_unit: ?u16 = null,
    gps: ?JsonGps = null,
};
const JsonFile = struct {
    file: []const u8,
    /// The exact bytes of a name that is not UTF-8, in hex.
    path_bytes: ?[]const u8 = null,
    format: []const u8,
    width: u32,
    height: u32,
    color: ?[]const u8 = null,
    bits_per_pixel: ?u16 = null,
    alpha: ?bool = null,
    interlaced: ?bool = null,
    progressive: ?bool = null,
    animated: ?bool = null,
    dpi_x: ?u32 = null,
    dpi_y: ?u32 = null,
    frames: ?u32 = null,
    icc: ?[]const u8 = null,
    exif: ?JsonExif = null,
    file_size: u64 = 0,
};

pub const ParseError = error{ InvalidJson, OutOfMemory };

/// Parse the array of objects `writeJson` produces (as iinfo and igrep write
/// it). Unknown fields are ignored so newer output still reads. The result
/// and all strings in it belong to `arena`.
pub fn parseJson(arena: Allocator, bytes: []const u8) ParseError![]File {
    const items = std.json.parseFromSliceLeaky([]JsonFile, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    const out = try arena.alloc(File, items.len);
    for (items, out) |j, *f| {
        const format = filter_mod.parseFormat(j.format) orelse return error.InvalidJson;
        if (j.width == 0 or j.height == 0) return error.InvalidJson;
        var info: Info = .{
            .format = format,
            .width = j.width,
            .height = j.height,
            .color = j.color,
            .bits_per_pixel = j.bits_per_pixel,
            .alpha = j.alpha,
            .interlaced = j.interlaced,
            .progressive = j.progressive,
            .animated = j.animated,
            .dpi_x = j.dpi_x,
            .dpi_y = j.dpi_y,
            .frames = j.frames,
        };
        if (j.icc) |name| info.setIcc(name);
        var path = j.file;
        if (j.path_bytes) |hex| {
            if (hex.len == 0 or hex.len % 2 != 0) return error.InvalidJson;
            const raw = try arena.alloc(u8, hex.len / 2);
            path = std.fmt.hexToBytes(raw, hex) catch return error.InvalidJson;
        }
        f.* = .{
            .path = path,
            .size = j.file_size,
            .info = info,
            .exif = if (j.exif) |x| .{
                .make = x.make,
                .model = x.model,
                .lens_model = x.lens,
                .software = x.software,
                .date_taken = x.taken,
                .orientation = x.orientation,
                .exposure_time = x.exposure_seconds,
                .f_number = x.f_number,
                .iso = x.iso,
                .focal_length = x.focal_length_mm,
                .x_resolution = x.x_resolution,
                .y_resolution = x.y_resolution,
                .resolution_unit = x.resolution_unit,
                .gps = if (x.gps) |g| .{ .latitude = g.latitude, .longitude = g.longitude, .altitude = g.altitude } else null,
            } else null,
        };
    }
    return out;
}

fn yesNo(v: bool) []const u8 {
    return if (v) "yes" else "no";
}

pub fn writeText(w: *Io.Writer, f: File) Io.Writer.Error!void {
    const i = f.info;
    try w.writeAll("file:        ");
    try info_mod.writeSafe(w, f.path);
    try w.print("\nformat:      {s}\nsize:        {d} x {d} pixels ({d} pixels)\n", .{ i.format.name(), i.width, i.height, i.pixels() });
    if (i.color) |c| try w.print("color:       {s}\n", .{c});
    if (i.bits_per_pixel) |b| try w.print("bits/pixel:  {d}\n", .{b});
    if (i.alpha) |a| try w.print("alpha:       {s}\n", .{yesNo(a)});
    if (i.interlaced) |v| try w.print("interlaced:  {s}\n", .{yesNo(v)});
    if (i.progressive) |v| try w.print("progressive: {s}\n", .{yesNo(v)});
    if (i.animated) |v| try w.print("animated:    {s}\n", .{yesNo(v)});
    if (i.icc()) |n| {
        try w.writeAll("icc profile: ");
        try info_mod.writeSafe(w, n);
        try w.writeByte('\n');
    }
    if (i.frames) |n| try w.print("frames:      {d}\n", .{n});
    if (i.dpi_x) |x| {
        if (i.dpi_y) |y| try w.print("density:     {d} x {d} dpi\n", .{ x, y });
    }
    if (f.exif) |x| try exif_mod.writeText(w, x);
    try w.print("file size:   {d} bytes\n", .{f.size});
    if (f.meta) |m| {
        try w.print("metadata:    {d} entries\n", .{m.len});
        try meta_mod.writeText(w, m, "  ");
    }
}

test "text output hides control bytes in the file name and omits unknown fields" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeText(&w, .{ .path = "a\x1b[2Jb.gif", .size = 99, .info = .{ .format = .gif, .width = 3, .height = 2 } });
    try t.expect(std.mem.indexOf(u8, w.buffered(), "a?[2Jb.gif") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "alpha") == null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "camera") == null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "6 pixels") != null);
}

test "json output has nulls for unknown fields, escapes the name, and carries exif" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeJson(&w, .{ .path = "q\"x", .size = 10, .info = .{ .format = .png, .width = 1, .height = 1, .alpha = true } });
    const out = w.buffered();
    try t.expect(std.mem.indexOf(u8, out, "\"alpha\":true") != null);
    try t.expect(std.mem.indexOf(u8, out, "\"interlaced\":null") != null);
    try t.expect(std.mem.indexOf(u8, out, "\"exif\":null") != null);
    try t.expect(std.mem.indexOf(u8, out, "q\\\"x") != null);
    w = Io.Writer.fixed(&buf);
    try writeJson(&w, .{ .path = "x", .size = 1, .info = .{ .format = .jpeg, .width = 1, .height = 1 }, .exif = .{ .make = "Canon", .iso = 100 } });
    try t.expect(std.mem.indexOf(u8, w.buffered(), "\"exif\":{\"make\":\"Canon\"") != null);
}

test "parseJson reads what writeJson wrote (round trip)" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = [_]File{
        .{ .path = "a \"b\".jpg", .size = 123, .info = .{ .format = .jpeg, .width = 640, .height = 480, .color = "ycbcr", .bits_per_pixel = 24, .alpha = false, .progressive = true }, .exif = .{
            .make = "Canon",
            .model = "EOS",
            .date_taken = "2024:05:06 07:08:09",
            .orientation = 6,
            .exposure_time = 0.004,
            .f_number = 2.8,
            .iso = 400,
            .gps = .{ .latitude = 47.5, .longitude = -122.25, .altitude = 12 },
        } },
        .{ .path = "b.png", .size = 9, .info = .{ .format = .png, .width = 2, .height = 2, .alpha = true } },
    };
    var buf: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte('[');
    try writeJson(&w, original[0]);
    try w.writeByte(',');
    try writeJson(&w, original[1]);
    try w.writeByte(']');
    const first = try arena.dupe(u8, w.buffered());

    const parsed = try parseJson(arena, first);
    try t.expectEqual(@as(usize, 2), parsed.len);
    try t.expectEqualStrings("a \"b\".jpg", parsed[0].path);
    try t.expectEqual(@as(?u16, 6), parsed[0].exif.?.orientation);
    try t.expect(parsed[1].exif == null);

    // Writing the parsed files gives the same text again.
    var buf2: [4096]u8 = undefined;
    var w2 = Io.Writer.fixed(&buf2);
    try w2.writeByte('[');
    try writeJson(&w2, parsed[0]);
    try w2.writeByte(',');
    try writeJson(&w2, parsed[1]);
    try w2.writeByte(']');
    try t.expectEqualStrings(first, w2.buffered());
}

test "parseJson rejects malformed input and bad values, tolerates extra fields" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expectError(error.InvalidJson, parseJson(arena, "not json"));
    try t.expectError(error.InvalidJson, parseJson(arena, "{}"));
    try t.expectError(error.InvalidJson, parseJson(arena, "[{\"file\":\"x\"}]"));
    try t.expectError(error.InvalidJson, parseJson(arena, "[{\"file\":\"x\",\"format\":\"aiff\",\"width\":1,\"height\":1}]"));
    try t.expectError(error.InvalidJson, parseJson(arena, "[{\"file\":\"x\",\"format\":\"png\",\"width\":0,\"height\":1}]"));
    const ok = try parseJson(arena, "[{\"file\":\"x\",\"format\":\"PNG\",\"width\":3,\"height\":1,\"new_field\":[1,2]}]");
    try t.expectEqual(@as(u32, 3), ok[0].info.width);
    try t.expectEqual(@as(usize, 0), (try parseJson(arena, "[]")).len);
}
