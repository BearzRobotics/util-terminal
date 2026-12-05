// SPDX-License-Identifier: GPL-2.0-or-later
//! iinfo: display image metadata read from file headers (no decoding).

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const json = core.json;
const root = @import("../../root.zig");
const info_mod = root.media.image.info;

/// Largest file read (it is held whole while the header is examined).
const max_input_bytes = 64 * 1024 * 1024;

const help_text =
    \\Usage: iinfo [OPTION]... FILE...
    \\Display image metadata read from the file headers. Pixels are not decoded,
    \\so damaged and very large images can be inspected safely. FILE '-' reads
    \\standard input.
    \\
    \\Reads PNG, JPEG, GIF, BMP, QOI, WebP and netpbm headers.
    \\
    \\  -j, --json          write one JSON array with an object per file
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 success; 1 a file could not be read or is not a recognised
    \\image; 2 usage error; 4 output error.
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var as_json = false;
    var p = getopt.Parser.init(ctx, "j", &.{
        .{ .name = "json", .id = 'j' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "iinfo (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'j' => as_json = true,
            else => unreachable,
        },
    };
    const files = p.operands.items;
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    var status: u8 = 0;
    if (as_json) w.writeByte('[') catch return 4;
    var first = true;
    for (files) |path| {
        const data = readInput(ctx, path) orelse {
            status = 1;
            continue;
        };
        defer ctx.gpa.free(data);
        const info = info_mod.read(data) orelse {
            cli.warn(ctx, "{s}: not a recognised or readable image header", .{path});
            status = 1;
            continue;
        };
        if (as_json) {
            if (!first) w.writeByte(',') catch return 4;
            renderJson(w, path, data.len, info) catch return 4;
        } else {
            if (!first) w.writeByte('\n') catch return 4;
            renderText(w, path, data.len, info) catch return 4;
        }
        first = false;
    }
    if (as_json) w.writeAll("]\n") catch return 4;
    w.flush() catch return 4;
    return status;
}

fn yesNo(v: bool) []const u8 {
    return if (v) "yes" else "no";
}

/// Write `text` with control bytes replaced by '?': file names are untrusted
/// and must not be able to inject escape sequences into the terminal.
fn writeSafe(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |b| try w.writeByte(if (b < 0x20 or b == 0x7f) '?' else b);
}

pub fn renderText(w: *Io.Writer, path: []const u8, size: usize, i: info_mod.Info) Io.Writer.Error!void {
    try w.writeAll("file:        ");
    try writeSafe(w, path);
    try w.print("\nformat:      {s}\nsize:        {d} x {d} pixels ({d} pixels)\n", .{ i.format.name(), i.width, i.height, i.pixels() });
    if (i.color) |c| try w.print("color:       {s}\n", .{c});
    if (i.bits_per_pixel) |b| try w.print("bits/pixel:  {d}\n", .{b});
    if (i.alpha) |a| try w.print("alpha:       {s}\n", .{yesNo(a)});
    if (i.interlaced) |v| try w.print("interlaced:  {s}\n", .{yesNo(v)});
    if (i.progressive) |v| try w.print("progressive: {s}\n", .{yesNo(v)});
    if (i.animated) |v| try w.print("animated:    {s}\n", .{yesNo(v)});
    try w.print("file size:   {d} bytes\n", .{size});
}

fn optBool(w: *Io.Writer, v: ?bool) Io.Writer.Error!void {
    try w.writeAll(if (v) |b| (if (b) "true" else "false") else "null");
}

pub fn renderJson(w: *Io.Writer, path: []const u8, size: usize, i: info_mod.Info) Io.Writer.Error!void {
    try w.writeAll("{\"file\":");
    try json.writeString(w, path);
    try w.print(",\"format\":\"{s}\",\"width\":{d},\"height\":{d},\"pixels\":{d},\"color\":", .{ i.format.name(), i.width, i.height, i.pixels() });
    try json.writeOptString(w, i.color);
    try w.writeAll(",\"bits_per_pixel\":");
    if (i.bits_per_pixel) |b| try w.print("{d}", .{b}) else try w.writeAll("null");
    try w.writeAll(",\"alpha\":");
    try optBool(w, i.alpha);
    try w.writeAll(",\"interlaced\":");
    try optBool(w, i.interlaced);
    try w.writeAll(",\"progressive\":");
    try optBool(w, i.progressive);
    try w.writeAll(",\"animated\":");
    try optBool(w, i.animated);
    try w.print(",\"file_size\":{d}}}", .{size});
}

/// Read a whole input; null (after printing a diagnostic) on failure.
fn readInput(ctx: cli.Context, path: []const u8) ?[]u8 {
    if (std.mem.eql(u8, path, "-")) {
        var rbuf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(ctx.io, &rbuf);
        return r.interface.allocRemaining(ctx.gpa, .limited(max_input_bytes)) catch |e| {
            switch (e) {
                error.StreamTooLong => cli.warn(ctx, "standard input: larger than {d} MiB", .{max_input_bytes >> 20}),
                else => cli.warn(ctx, "standard input: read failed", .{}),
            }
            return null;
        };
    }
    return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(max_input_bytes)) catch |e| {
        switch (e) {
            error.StreamTooLong => cli.warn(ctx, "{s}: larger than {d} MiB", .{ path, max_input_bytes >> 20 }),
            error.FileNotFound => cli.warn(ctx, "{s}: no such file", .{path}),
            else => cli.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) }),
        }
        return null;
    };
}

test "text output hides control bytes in the file name and omits unknown fields" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try renderText(&w, "a\x1b[2Jb.gif", 99, .{ .format = .gif, .width = 3, .height = 2 });
    try t.expect(std.mem.indexOf(u8, w.buffered(), "a?[2Jb.gif") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "alpha") == null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "6 pixels") != null);
}

test "json output has nulls for unknown fields and escapes the name" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try renderJson(&w, "q\"x", 10, .{ .format = .png, .width = 1, .height = 1, .alpha = true });
    const out = w.buffered();
    try t.expect(std.mem.indexOf(u8, out, "\"alpha\":true") != null);
    try t.expect(std.mem.indexOf(u8, out, "\"interlaced\":null") != null);
    try t.expect(std.mem.indexOf(u8, out, "q\\\"x") != null);
}
