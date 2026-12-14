// SPDX-License-Identifier: GPL-2.0-or-later
//! iresize: make a resized copy of images as PNG files. The originals are
//! never changed.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const job = @import("../convert_job.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const image = root.media.image;

const help_text =
    \\Usage: iresize [OPTION]... FILE...
    \\Write a resized copy of each image as a PNG file and print its name. The
    \\originals are never changed. Without --output or --output-dir the copy is
    \\next to the original, named NAME-resized.png.
    \\
    \\Size (one of; the aspect ratio is kept unless --exact):
    \\  -W, --width=PX      fit within this width
    \\  -H, --height=PX     fit within this height
    \\  -p, --percent=N     scale to N percent (1-1000)
    \\      --exact=WxH     exactly this size, ignoring the aspect ratio
    \\  -e, --enlarge       let --width and --height make pictures larger
    \\                        (by default they only make them smaller)
    \\
    \\Output:
    \\  -o, --output=FILE       write the single copy to FILE
    \\  -d, --output-dir=DIR    write copies into DIR
    \\  -S, --suffix=TEXT       name suffix (default -resized)
    \\  -f, --force             replace files that exist
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Reads the formats iinfo does; writes PNG only. Turned photos are made
    \\upright (EXIF orientation). Results are at most 100 megapixels.
    \\
    \\Exit status: 0 success; 1 a file could not be read or written; 2 usage
    \\error; 4 output error.
    \\
    \\Examples:
    \\  iresize --width=800 photo.jpg
    \\  iresize -p 50 -d small/ *.png
    \\  iresize --exact=64x64 --force -o icon.png logo.png
    \\
    \\See iresize(1) in the manual (man iresize).
    \\
;

const max_side = 65535;

pub fn main(ctx: cli.Context) u8 {
    var width: ?u32 = null;
    var height: ?u32 = null;
    var percent: ?u32 = null;
    var exact: ?struct { w: u32, h: u32 } = null;
    var enlarge = false;
    var output: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var suffix: []const u8 = "-resized";
    var force = false;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hW:H:p:eo:d:S:f", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "width", .arg = .required, .id = 'W' },
        .{ .name = "height", .arg = .required, .id = 'H' },
        .{ .name = "percent", .arg = .required, .id = 'p' },
        .{ .name = "exact", .arg = .required, .id = 1100 },
        .{ .name = "enlarge", .id = 'e' },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "output-dir", .arg = .required, .id = 'd' },
        .{ .name = "suffix", .arg = .required, .id = 'S' },
        .{ .name = "force", .id = 'f' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "iresize (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'W' => width = number(ctx, o.arg.?, max_side) orelse return 2,
            'H' => height = number(ctx, o.arg.?, max_side) orelse return 2,
            'p' => percent = number(ctx, o.arg.?, 1000) orelse return 2,
            1100 => {
                const x = std.mem.indexOfAny(u8, o.arg.?, "xX") orelse {
                    getopt.usageError(ctx, "invalid size: '{s}' (use WIDTHxHEIGHT)", .{o.arg.?});
                    return 2;
                };
                const ew = number(ctx, o.arg.?[0..x], max_side) orelse return 2;
                const eh = number(ctx, o.arg.?[x + 1 ..], max_side) orelse return 2;
                exact = .{ .w = ew, .h = eh };
            },
            'e' => enlarge = true,
            'o' => output = o.arg.?,
            'd' => out_dir = o.arg.?,
            'S' => suffix = o.arg.?,
            'f' => force = true,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const operands = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .changes_files = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (operands.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }
    const modes = @as(u8, @intFromBool(width != null or height != null)) + @intFromBool(percent != null) + @intFromBool(exact != null);
    if (modes != 1) {
        getopt.usageError(ctx, "give exactly one of --width/--height, --percent or --exact", .{});
        return 2;
    }
    if (output != null and (operands.len != 1 or out_dir != null)) {
        getopt.usageError(ctx, "--output takes exactly one file and cannot be used with --output-dir", .{});
        return 2;
    }
    if (std.mem.indexOfScalar(u8, suffix, '/') != null) {
        getopt.usageError(ctx, "the suffix cannot contain '/'", .{});
        return 2;
    }

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    var failed = false;
    // A result may not be one of the inputs, or one result another.
    var claims: job.Claims = .init(ctx, operands);
    defer claims.deinit(ctx);
    for (operands) |path| {
        const rule: Rule = if (exact) |e| .{ .exact = .{ e.w, e.h } } else if (percent) |pc| .{ .percent = pc } else .{ .fit = .{ width, height, enlarge } };
        const dest = destination(ctx, path, output, out_dir, suffix) orelse {
            failed = true;
            continue;
        };
        defer ctx.gpa.free(dest);
        if (one(ctx, &claims, path, dest, rule, force)) {
            safe_text.writeLine(w, dest, safe_text.stdoutIsTerminal(ctx)) catch return 4;
        } else failed = true;
    }
    w.flush() catch return 4;
    return if (failed) 1 else 0;
}

const Rule = union(enum) {
    fit: struct { ?u32, ?u32, bool },
    percent: u32,
    exact: struct { u32, u32 },
};

fn number(ctx: cli.Context, text: []const u8, max: u32) ?u32 {
    const n = std.fmt.parseInt(u32, text, 10) catch 0;
    if (n < 1 or n > max) {
        getopt.usageError(ctx, "invalid number: '{s}'", .{text});
        return null;
    }
    return n;
}

/// The size the result should have, or null if it would be too big or empty.
pub fn target(rule: Rule, sw: u32, sh: u32) ?image.scale.Size {
    var dw: u64 = undefined;
    var dh: u64 = undefined;
    switch (rule) {
        .exact => |e| {
            dw = e[0];
            dh = e[1];
        },
        .percent => |pc| {
            dw = @max(1, @as(u64, sw) * pc / 100);
            dh = @max(1, @as(u64, sh) * pc / 100);
        },
        .fit => |f| {
            const mw: u64 = f[0] orelse std.math.maxInt(u32);
            const mh: u64 = f[1] orelse std.math.maxInt(u32);
            // Scale factor as a fraction: the smaller of mw/sw and mh/sh.
            const by_width = mw * sh <= mh * sw;
            if (by_width) {
                dw = mw;
                dh = @max(1, @as(u64, sh) * mw / sw);
            } else {
                dh = mh;
                dw = @max(1, @as(u64, sw) * mh / sh);
            }
            if (!f[2] and (dw > sw or dh > sh)) {
                dw = sw;
                dh = sh;
            }
        },
    }
    if (dw == 0 or dh == 0 or dw > 65535 or dh > 65535) return null;
    if (dw * dh > image.decode.max_pixels) return null;
    return .{ .width = @intCast(dw), .height = @intCast(dh) };
}

/// Where the copy of `path` goes; owned by the caller.
fn destination(ctx: cli.Context, path: []const u8, output: ?[]const u8, out_dir: ?[]const u8, suffix: []const u8) ?[]u8 {
    if (output) |o| return ctx.gpa.dupe(u8, o) catch null;
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    const stem = if (dot) |d| (if (d > 0) base[0..d] else base) else base;
    const dir: []const u8 = out_dir orelse (std.fs.path.dirname(path) orelse ".");
    return std.fmt.allocPrint(ctx.gpa, "{s}/{s}{s}.png", .{ std.mem.trimEnd(u8, dir, "/"), stem, suffix }) catch null;
}

fn one(ctx: cli.Context, claims: *job.Claims, path: []const u8, dest: []const u8, rule: Rule, force: bool) bool {
    if (job.namedNotPng(dest)) {
        safe_text.warn(ctx, "{s}: the result is a PNG; name it .png", .{dest});
        return false;
    }
    // Refuses the original itself, even with --force.
    if (!job.mayWrite(ctx, claims.*, path, dest, force)) return false;
    const loaded = image.load.fromFile(ctx.gpa, ctx.io, path) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, image.load.describe(e) });
        return false;
    };
    defer loaded.pixels.deinit(ctx.gpa);
    const sw: u32 = @intCast(loaded.pixels.width);
    const sh: u32 = @intCast(loaded.pixels.height);
    const t = target(rule, sw, sh) orelse {
        safe_text.warn(ctx, "{s}: the result would be empty or larger than 100 megapixels", .{path});
        return false;
    };
    var scaled: ?[]u8 = null;
    defer if (scaled) |b| ctx.gpa.free(b);
    var px: []const u8 = loaded.pixels.rgba;
    if (t.width != sw or t.height != sh) {
        scaled = image.scale.resize(ctx.gpa, px, sw, sh, t.width, t.height) catch {
            safe_text.warn(ctx, "{s}: out of memory", .{path});
            return false;
        };
        px = scaled.?;
    }
    const png = image.png_write.encode(ctx.gpa, px, t.width, t.height, &.{}, image.png_write.isOpaque(px)) catch {
        safe_text.warn(ctx, "{s}: cannot encode the result", .{path});
        return false;
    };
    defer ctx.gpa.free(png);
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    job.writeBeside(ctx.io, arena.allocator(), dest, png, force, .default_file) catch |e| {
        safe_text.warn(ctx, "{s}: cannot write ({s})", .{ dest, @errorName(e) });
        return false;
    };
    claims.wrote(ctx, dest);
    return true;
}

test "target: fit only shrinks unless enlarging is allowed" {
    const t = std.testing;
    const a = target(.{ .fit = .{ 50, null, false } }, 200, 100).?;
    try t.expectEqual(@as(u32, 50), a.width);
    try t.expectEqual(@as(u32, 25), a.height);
    const same = target(.{ .fit = .{ 500, null, false } }, 200, 100).?;
    try t.expectEqual(@as(u32, 200), same.width);
    const big = target(.{ .fit = .{ 400, null, true } }, 200, 100).?;
    try t.expectEqual(@as(u32, 400), big.width);
    try t.expectEqual(@as(u32, 200), big.height);
    const both = target(.{ .fit = .{ 100, 20, false } }, 200, 100).?;
    try t.expectEqual(@as(u32, 40), both.width);
    try t.expectEqual(@as(u32, 20), both.height);
}

test "target: percent and exact, and the size limit" {
    const t = std.testing;
    const h = target(.{ .percent = 50 }, 101, 51).?;
    try t.expectEqual(@as(u32, 50), h.width);
    try t.expectEqual(@as(u32, 25), h.height);
    const e = target(.{ .exact = .{ 7, 9 } }, 100, 100).?;
    try t.expectEqual(@as(u32, 9), e.height);
    try t.expect(target(.{ .exact = .{ 20000, 20000 } }, 10, 10) == null);
    try t.expect(target(.{ .percent = 1000 }, 60000, 60000) == null);
}

test "help names every option" {
    inline for (.{ "--width", "--height", "--percent", "--exact", "--enlarge", "--output", "--output-dir", "--suffix", "--force" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}
