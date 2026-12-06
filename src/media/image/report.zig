// SPDX-License-Identifier: GPL-2.0-or-later
//! How image metadata is presented: one JSON object per file, shared by every
//! command that reports it (iinfo, igrep) so their fields agree, and the text
//! block iinfo prints.

const std = @import("std");
const Io = std.Io;
const json = @import("util_core").json;
const info_mod = @import("info.zig");
const exif_mod = @import("exif.zig");
const Info = info_mod.Info;

/// What is known about one file.
pub const File = struct {
    path: []const u8,
    size: u64,
    info: Info,
    exif: ?exif_mod.Exif = null,
};

pub fn writeJson(w: *Io.Writer, f: File) Io.Writer.Error!void {
    const i = f.info;
    try w.writeAll("{\"file\":");
    try json.writeString(w, f.path);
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
    try w.writeAll(",\"exif\":");
    try exif_mod.writeJson(w, f.exif);
    try w.print(",\"file_size\":{d}}}", .{f.size});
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
    if (f.exif) |x| try exif_mod.writeText(w, x);
    try w.print("file size:   {d} bytes\n", .{f.size});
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
