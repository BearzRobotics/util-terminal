// SPDX-License-Identifier: GPL-2.0-or-later
//! iinfo: display image metadata read from file headers (no decoding).

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const info_mod = root.media.image.info;
const exif_mod = root.media.image.exif;
const report = root.media.image.report;

/// How much of a file is read: the header and the EXIF block (at most 64 KiB in a JPEG) are at the start,
/// and reading whole photographs would make a folder of them take minutes on a
/// spinning disk. The file size still comes from the file system.
const header_bytes = 256 * 1024;
/// Largest standard input accepted (it cannot be read in part).
const max_stdin_bytes = 64 * 1024 * 1024;

const help_text =
    \\Usage: iinfo [OPTION]... FILE...
    \\Display image metadata read from the file headers. Pixels are not decoded,
    \\so damaged and very large images can be inspected safely. FILE '-' reads
    \\standard input.
    \\
    \\Reads PNG, JPEG, GIF, BMP, QOI, WebP and netpbm headers, and the EXIF data
    \\of JPEG, PNG and WebP files (camera, lens, date, exposure, orientation, GPS).
    \\
    \\  -a, --all           list all the metadata: every EXIF tag, XMP, IPTC, PNG
    \\                      text chunks, comments (custom ones too)
    \\  -j, --json[=lines]  write one JSON array with an object per file
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 success; 1 a file could not be read or is not a recognised
    \\image; 2 usage error; 4 output error.
    \\
    \\Examples:
    \\  iinfo photo.jpg
    \\  iinfo --json *.png | jq '.[] | select(.alpha)'
    \\
    \\See iinfo(1) in the manual (man iinfo).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var as_json: ?root.pipeline.Json = null;
    var json_in = false;
    var all = false;
    var p = getopt.Parser.init(ctx, "hja", &.{
        .{ .name = "all", .id = 'a' },
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "json", .arg = .optional, .id = 'j' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "iinfo (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'a' => all = true,
            'j' => as_json = root.pipeline.jsonValue(ctx, o.arg) orelse return 2,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{})) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    var status: u8 = 0;
    root.pipeline.begin(w, as_json) catch return 4;
    var first = true;
    for (files) |path| {
        const input = readInput(ctx, path) orelse {
            status = 1;
            continue;
        };
        defer ctx.gpa.free(input.data);
        const data = input.data;
        const info = info_mod.read(data) orelse {
            safe_text.warn(ctx, "{s}: not a recognised or readable image header", .{path});
            status = 1;
            continue;
        };
        var meta_arena: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer meta_arena.deinit();
        const entries: ?[]const root.media.meta.Entry = if (all) (root.media.image.meta.collect(meta_arena.allocator(), data, info) catch {
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        }) else null;
        const file: report.File = .{ .path = path, .size = input.size, .info = info, .exif = exif_mod.read(data, info.format), .meta = entries };
        if (as_json != null) {
            root.pipeline.separate(w, as_json, first) catch return 4;
            report.writeJson(w, file) catch return 4;
            root.pipeline.finish(w, as_json) catch return 4;
        } else {
            if (!first) w.writeByte('\n') catch return 4;
            report.writeText(w, file) catch return 4;
        }
        first = false;
    }
    root.pipeline.end(w, as_json) catch return 4;
    w.flush() catch return 4;
    return status;
}

/// An input's first bytes and its full size.
const Input = struct {
    data: []u8,
    size: u64,
};

fn readStream(ctx: cli.Context, file: Io.File, buf: []u8) !usize {
    var rbuf: [4096]u8 = undefined;
    var r = file.readerStreaming(ctx.io, &rbuf);
    return r.interface.readSliceShort(buf);
}

/// Read the start of `path` (all of standard input for `-`); null, after
/// printing a diagnostic, on failure.
fn readInput(ctx: cli.Context, path: []const u8) ?Input {
    if (std.mem.eql(u8, path, "-")) {
        var rbuf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(ctx.io, &rbuf);
        const data = r.interface.allocRemaining(ctx.gpa, .limited(max_stdin_bytes)) catch |e| {
            switch (e) {
                error.StreamTooLong => safe_text.warn(ctx, "standard input: larger than {d} MiB", .{max_stdin_bytes >> 20}),
                else => safe_text.warn(ctx, "standard input: read failed", .{}),
            }
            return null;
        };
        return .{ .data = data, .size = data.len };
    }
    const file = Io.Dir.cwd().openFile(ctx.io, path, .{}) catch |e| {
        switch (e) {
            error.FileNotFound => safe_text.warn(ctx, "{s}: no such file", .{path}),
            else => safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) }),
        }
        return null;
    };
    defer file.close(ctx.io);
    const size = (file.stat(ctx.io) catch |e| {
        safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) });
        return null;
    }).size;
    // A pipe, a process substitution or a /proc file says 0: read it as a stream.
    const streamed = size == 0;
    const buf = ctx.gpa.alloc(u8, if (streamed) header_bytes else @intCast(@min(size, header_bytes))) catch {
        safe_text.warn(ctx, "out of memory", .{});
        return null;
    };
    const n = (if (streamed) readStream(ctx, file, buf) else file.readPositionalAll(ctx.io, buf, 0)) catch |e| {
        ctx.gpa.free(buf);
        safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) });
        return null;
    };
    return .{ .data = ctx.gpa.realloc(buf, n) catch buf[0..n], .size = size };
}
