// SPDX-License-Identifier: GPL-2.0-or-later
//! iinfo: display image metadata read from file headers (no decoding).

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const info_mod = root.media.image.info;
const exif_mod = root.media.image.exif;
const report = root.media.image.report;

/// Largest file read (it is held whole while the header is examined).
const max_input_bytes = 64 * 1024 * 1024;

const help_text =
    \\Usage: iinfo [OPTION]... FILE...
    \\Display image metadata read from the file headers. Pixels are not decoded,
    \\so damaged and very large images can be inspected safely. FILE '-' reads
    \\standard input.
    \\
    \\Reads PNG, JPEG, GIF, BMP, QOI, WebP and netpbm headers, and the EXIF data
    \\of JPEG, PNG and WebP files (camera, lens, date, exposure, orientation, GPS).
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
        const file: report.File = .{ .path = path, .size = data.len, .info = info, .exif = exif_mod.read(data, info.format) };
        if (as_json) {
            if (!first) w.writeByte(',') catch return 4;
            report.writeJson(w, file) catch return 4;
        } else {
            if (!first) w.writeByte('\n') catch return 4;
            report.writeText(w, file) catch return 4;
        }
        first = false;
    }
    if (as_json) w.writeAll("]\n") catch return 4;
    w.flush() catch return 4;
    return status;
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
