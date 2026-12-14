// SPDX-License-Identifier: GPL-2.0-or-later
//! athumb: show or extract the cover picture inside an audio file's tags.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const job = @import("../convert_job.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const image = root.media.image;
const cover_mod = root.media.audio.cover;
const browse = root.media.video.browse;
const renderer = root.protocol.renderer;
const size_mod = root.terminal.size;

const help_text =
    \\Usage: athumb [OPTION]... FILE
    \\Show the cover picture stored in an audio file's tags (FLAC, MP3, Ogg
    \\Vorbis and Opus). On a terminal the picture is drawn, with Kitty, iTerm2 or
    \\Sixel graphics, else made of characters; otherwise (standard output
    \\redirected) its bytes are written as they are in the file.
    \\
    \\  -o, --output=FILE   write the picture's bytes to FILE ('-' for standard
    \\                        output, which must not be a terminal)
    \\  -f, --force         let --output replace a file that exists
    \\  -i, --info          describe the picture instead of showing it
    \\  -j, --json          with --info: write a JSON object
    \\  -c, --cols=N        widest the picture is drawn, in cells (default 40)
    \\  -r, --rows=N        tallest the picture is drawn, in cells (default 20)
    \\  -t, --timeout=MS    wait at most MS milliseconds for the terminal
    \\                        (1-60000, default 500)
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 success; 1 no picture in the file, or it cannot be read or
    \\decoded; 2 usage error; 4 output error.
    \\
    \\Examples:
    \\  athumb album/01.flac
    \\  athumb -o cover.jpg album/01.mp3
    \\  athumb --info --json song.opus
    \\
    \\See athumb(1) in the manual (man athumb).
    \\
;

const max_file_bytes = 256 * 1024 * 1024;

pub fn main(ctx: cli.Context) u8 {
    var output: ?[]const u8 = null;
    var force = false;
    var info_only = false;
    var as_json = false;
    var max_cols: u32 = 40;
    var max_rows: u32 = 20;
    var timeout_ms: i32 = 500;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "ho:fijc:r:t:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "force", .id = 'f' },
        .{ .name = "info", .id = 'i' },
        .{ .name = "json", .id = 'j' },
        .{ .name = "cols", .arg = .required, .id = 'c' },
        .{ .name = "rows", .arg = .required, .id = 'r' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "athumb (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'o' => output = o.arg.?,
            'f' => force = true,
            'i' => info_only = true,
            'j' => as_json = true,
            'c' => max_cols = number(ctx, o.arg.?, 1000) orelse return 2,
            'r' => max_rows = number(ctx, o.arg.?, 1000) orelse return 2,
            't' => {
                const n = number(ctx, o.arg.?, 60000) orelse return 2;
                timeout_ms = @intCast(n);
            },
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .one = true, .changes_files = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len != 1) {
        if (files.len == 0)
            getopt.usageError(ctx, "missing file operand", .{})
        else
            getopt.usageError(ctx, "extra operand '{s}'", .{files[1]});
        return 2;
    }
    if (as_json and !info_only) {
        getopt.usageError(ctx, "--json needs --info", .{});
        return 2;
    }
    const path = files[0];

    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(max_file_bytes)) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, if (e == error.FileNotFound) "no such file" else if (e == error.StreamTooLong) "larger than 256 MiB" else "cannot be read" });
        return 1;
    };
    const c = (cover_mod.find(arena, data) catch {
        safe_text.warn(ctx, "out of memory", .{});
        return 1;
    }) orelse {
        safe_text.warn(ctx, "{s}: no cover picture in the tags (or not a FLAC, MP3, Ogg Vorbis or Opus file)", .{path});
        return 1;
    };
    const fmt = image.format.sniff(c.data);

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    const stdout_tty = Io.File.stdout().isTty(ctx.io) catch false;

    if (info_only) {
        const dims: ?struct { w: u32, h: u32 } = if (fmt) |_| (if (image.info.read(c.data[0..@min(c.data.len, 256 * 1024)])) |i| .{ .w = i.width, .h = i.height } else null) else null;
        writeInfo(w, path, c, fmt, dims, as_json) catch return 4;
        w.flush() catch return 4;
        return 0;
    }

    if (output != null or !stdout_tty) {
        if (output) |o| if (!std.mem.eql(u8, o, "-")) {
            if (!job.mayWrite(ctx, .{}, path, o, force)) return 1;
            // Under a name of its own, then renamed: a link at the name is
            // replaced, never written through, and a failure keeps the old file.
            job.writeBeside(ctx.io, arena, o, c.data, force, .default_file) catch |e| {
                safe_text.warn(ctx, "{s}: cannot write ({s})", .{ o, @errorName(e) });
                return 4;
            };
            return 0;
        };
        if (stdout_tty) {
            safe_text.warn(ctx, "not writing a picture to a terminal; use --output FILE", .{});
            return 4;
        }
        w.writeAll(c.data) catch return 4;
        w.flush() catch return 4;
        return 0;
    }

    // Draw it.
    if (fmt == null) {
        safe_text.warn(ctx, "{s}: the cover is not a picture format this program reads", .{path});
        return 1;
    }
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    const detected = root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms }) catch |e| switch (e) {
        error.Interrupted => return 130,
        else => {
            safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
            return 4;
        },
    };
    var backend = renderer.select(&detected, null).backend;
    // athumb does not wrap graphics for a multiplexer.
    if (backend == .kitty and hints.multiplexer != .none) backend = .ansi;

    const loaded = image.load.fromBytes(ctx.gpa, c.data) catch |e| {
        safe_text.warn(ctx, "{s}: the cover cannot be shown: {s}", .{ path, image.load.describe(e) });
        return 1;
    };
    defer loaded.pixels.deinit(ctx.gpa);
    const term = size_mod.query(Io.File.stdout()) orelse size_mod.Size{ .cols = 80, .rows = 24, .cell_width = size_mod.default_cell_width, .cell_height = size_mod.default_cell_height, .cell_known = false };
    const pw: u32 = @intCast(loaded.pixels.width);
    const ph: u32 = @intCast(loaded.pixels.height);
    const cells = browse.previewCells(pw, ph, term.cell_width, term.cell_height, @min(max_cols, term.cols), @min(max_rows, term.rows -| 1));
    var send_w = pw;
    var send_h = ph;
    var send: []const u8 = loaded.pixels.rgba;
    var small: ?[]u8 = null;
    defer if (small) |b| ctx.gpa.free(b);
    if (term.cell_known and backend == .kitty) {
        const fit = image.scale.fit(pw, ph, cells.cols * term.cell_width, cells.rows * term.cell_height);
        if (fit.width < pw and fit.width > 0 and fit.height > 0) {
            if (image.scale.shrink(ctx.gpa, loaded.pixels.rgba, pw, ph, fit.width, fit.height)) |b| {
                small = b;
                send = b;
                send_w = fit.width;
                send_h = fit.height;
            } else |_| {}
        }
    }
    const side = size_mod.oneSide(pw, ph, .{ .cols = cells.cols, .rows = cells.rows }, term.cell_width, term.cell_height, term.cell_known);
    renderer.render(w, backend, .{ .rgba = .{ .width = send_w, .height = send_h, .data = send } }, .{
        .columns = side.columns,
        .rows = side.rows,
        .gpa = ctx.gpa,
        .cell_width = term.cell_width,
        .cell_height = term.cell_height,
        .colors = renderer.colorsFor(hints),
    }) catch return 4;
    w.writeAll("\n") catch return 4;
    w.flush() catch return 4;
    return 0;
}

fn number(ctx: cli.Context, text: []const u8, max: u32) ?u32 {
    const n = std.fmt.parseInt(u32, text, 10) catch 0;
    if (n < 1 or n > max) {
        getopt.usageError(ctx, "invalid number: '{s}'", .{text});
        return null;
    }
    return n;
}

fn writeInfo(w: *Io.Writer, path: []const u8, c: cover_mod.Cover, fmt: ?image.format.Format, dims: anytype, as_json: bool) Io.Writer.Error!void {
    const kinds = [_][]const u8{ "other", "file icon", "other file icon", "front cover", "back cover", "leaflet", "media", "lead artist", "artist", "conductor", "band", "composer", "lyricist", "recording location", "during recording", "during performance", "screen capture", "bright fish", "illustration", "band logo", "publisher logo" };
    const kind: []const u8 = if (c.kind < kinds.len) kinds[c.kind] else "other";
    const format_name: []const u8 = if (fmt) |f| f.name() else "unknown";
    if (as_json) {
        try w.writeByte('{');
        try root.pipeline.writePath(w, path);
        try w.writeAll(", \"type\": ");
        try std.json.Stringify.value(kind, .{}, w);
        try w.writeAll(", \"mime\": ");
        try std.json.Stringify.value(c.mime, .{}, w);
        try w.print(", \"format\": \"{s}\", \"bytes\": {d}", .{ format_name, c.data.len });
        if (dims) |d| try w.print(", \"width\": {d}, \"height\": {d}", .{ d.w, d.h });
        try w.writeAll("}\n");
        return;
    }
    try w.print("type:   {s}\n", .{kind});
    try w.writeAll("mime:   ");
    try root.media.image.info.writeSafe(w, c.mime);
    try w.print("\nformat: {s}\nbytes:  {d}\n", .{ format_name, c.data.len });
    if (dims) |d| try w.print("size:   {d} x {d}\n", .{ d.w, d.h });
}

test "help names every option" {
    inline for (.{ "--output", "--info", "--json", "--cols", "--rows", "--timeout" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}
