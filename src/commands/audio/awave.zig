// SPDX-License-Identifier: GPL-2.0-or-later
//! awave: draw an audio file's waveform or spectrogram in the terminal.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const decode = root.media.audio.decode;
const wave = root.media.audio.wave;
const spectrum = root.media.audio.spectrum;
const renderer = root.protocol.renderer;
const size_mod = root.terminal.size;
const require = root.terminal.require;

const help_text =
    \\Usage: awave [OPTION]... FILE
    \\Draw the waveform of an audio file: the lowest and highest level in each
    \\stretch of the sound, with the channels mixed together. On a terminal
    \\with Kitty graphics it is a picture; otherwise (or with --text) it is
    \\made of block characters. WAV, FLAC and MP3 are decoded here; other
    \\formats need ffmpeg.
    \\
    \\  -s, --spectrogram   draw how loud each frequency is instead: time to the
    \\                        right, 0 Hz at the bottom up to half the sample
    \\                        rate, brighter for louder
    \\  -c, --columns=N     width in columns (default: the terminal's, or 80;
    \\                        100 with --json)
    \\  -r, --rows=N        height in rows (default 8; 16 for a spectrogram)
    \\  -T, --text          block characters even where a picture is possible
    \\  -n, --normalize     scale so the loudest part reaches the full height
    \\  -j, --json          write the peaks as JSON, one object for the file; with
    \\                        -s, the levels in dB, rows from the top
    \\  -t, --timeout=MS    wait at most MS milliseconds for the terminal
    \\                        (1-60000, default 500)
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 success; 1 the file cannot be read or decoded; 2 usage
    \\error; 3 ffmpeg is needed and not installed; 4 output error.
    \\
    \\Examples:
    \\  awave song.flac
    \\  awave --spectrogram song.flac
    \\  awave --text --columns=60 --rows=4 song.mp3 > wave.txt
    \\
    \\See awave(1) in the manual (man awave).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var cols: ?u32 = null;
    var rows: ?u32 = null;
    var spectrogram = false;
    var text_only = false;
    var norm = false;
    var as_json = false;
    var timeout_ms: i32 = 500;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hc:r:Tnjt:s", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "columns", .arg = .required, .id = 'c' },
        .{ .name = "spectrogram", .id = 's' },
        .{ .name = "rows", .arg = .required, .id = 'r' },
        .{ .name = "text", .id = 'T' },
        .{ .name = "normalize", .id = 'n' },
        .{ .name = "json", .id = 'j' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "awave (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'c' => cols = number(ctx, o.arg.?, 2000) orelse return 2,
            'r' => rows = number(ctx, o.arg.?, 200) orelse return 2,
            'T' => text_only = true,
            'n' => norm = true,
            'j' => as_json = true,
            's' => spectrogram = true,
            't' => timeout_ms = @intCast(number(ctx, o.arg.?, 60000) orelse return 2),
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .one = true })) {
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
    const path = files[0];

    const stdout_tty = Io.File.stdout().isTty(ctx.io) catch false;
    const term = size_mod.query(Io.File.stdout());
    const width: u32 = cols orelse if (as_json) 100 else if (term) |t| t.cols else 80;

    var stream = openStream(ctx, path) orelse return lastStatus;
    var b = wave.Builder.init(ctx.gpa);
    defer b.deinit();
    var spec = spectrum.Builder.init(ctx.gpa);
    defer spec.deinit();
    var buf: [4096 * 8]i16 = undefined;
    while (true) {
        const got = stream.read(&buf);
        if (got == 0) break;
        const heard = buf[0 .. got * stream.channels];
        (if (spectrogram) spec.feed(heard, stream.channels) else {}) catch {
            _ = stream.close(false);
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        };
        b.feed(heard, stream.channels) catch {
            _ = stream.close(false);
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        };
    }
    const ended_ok = stream.close(true);
    b.finish() catch return 1;
    if (spectrogram) spec.finish() catch return 1;
    if (b.frames == 0) {
        const why = safe_text.whyNotReadable(ctx, path);
        if (!std.mem.eql(u8, why, "not a readable media file")) {
            safe_text.warn(ctx, "{s}: {s}", .{ path, why });
        } else safe_text.warn(ctx, "{s}: no sound could be decoded{s}", .{ path, if (ended_ok) "" else " (damaged, or an unsupported variant)" });
        return 1;
    }
    const seconds = @as(f64, @floatFromInt(b.frames)) / @as(f64, @floatFromInt(stream.rate));
    if (spectrogram) return writeSpectrogram(ctx, &spec, .{
        .path = path,
        .seconds = seconds,
        .rate = stream.rate,
        .channels = stream.channels,
        .width = width,
        .rows = rows orelse 16,
        .normalize = norm,
        .json = as_json,
        .picture = !text_only and stdout_tty,
        .term = term,
        .timeout_ms = timeout_ms,
    });
    const peaks = wave.columns(ctx.gpa, b.blocks.items, width) catch return 1;
    defer ctx.gpa.free(peaks);
    if (norm) wave.normalize(peaks);

    var obuf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &obuf);
    const w = &out.interface;

    if (as_json) {
        w.writeByte('{') catch return 4;
        root.pipeline.writePath(w, path) catch return 4;
        w.print(", \"duration\": {d:.3}, \"sample_rate\": {d}, \"channels\": {d}, \"peaks\": [", .{ seconds, stream.rate, stream.channels }) catch return 4;
        for (peaks, 0..) |pk, i| {
            if (i > 0) w.writeAll(", ") catch return 4;
            w.print("[{d}, {d}]", .{ pk.min, pk.max }) catch return 4;
        }
        w.writeAll("]}\n") catch return 4;
        w.flush() catch return 4;
        return 0;
    }

    var clock_buf: [24]u8 = undefined;
    const end_label = wave.clock(&clock_buf, seconds);
    if (!text_only and stdout_tty and drawPicture(ctx, w, peaks, rows orelse 8, term, timeout_ms)) {
        w.print("\n0:00{s: >[1]}\n", .{ end_label, if (width > 4) width - 4 else 1 }) catch return 4;
    } else {
        wave.renderText(w, peaks, rows orelse 8) catch return 4;
        w.print("\n0:00{s: >[1]}\n", .{ end_label, if (width > 4) width - 4 else 1 }) catch return 4;
    }
    w.flush() catch return 4;
    return 0;
}

var lastStatus: u8 = 1;

fn openStream(ctx: cli.Context, path: []const u8) ?decode.Stream {
    var head: [16]u8 = undefined;
    const file = Io.Dir.cwd().openFile(ctx.io, path, .{}) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, if (e == error.FileNotFound) "no such file" else "cannot be read" });
        lastStatus = 1;
        return null;
    };
    const n = file.readPositionalAll(ctx.io, &head, 0) catch 0;
    file.close(ctx.io);
    if (decode.Stream.nativeCandidate(head[0..n])) {
        if (decode.Stream.openNative(path)) |s| return s else |e| switch (e) {
            error.Unsupported => {},
            else => {
                safe_text.warn(ctx, "{s}: cannot start the decoder: {s}", .{ path, @errorName(e) });
                lastStatus = 1;
                return null;
            },
        }
    }
    if (decode.Stream.openFfmpeg(ctx.io, path)) |s| return s else |e| switch (e) {
        error.NotInstalled => {
            safe_text.warn(ctx, "{s}: needs ffmpeg to be read; install FFmpeg", .{path});
            lastStatus = 3;
        },
        else => {
            safe_text.warn(ctx, "{s}: cannot start ffmpeg: {s}", .{ path, @errorName(e) });
            lastStatus = 1;
        },
    }
    return null;
}

/// Draw the picture; false if the terminal cannot show it (the caller then
/// writes text).
fn drawPicture(ctx: cli.Context, w: *Io.Writer, peaks: []const wave.Peak, rows: u32, term: ?size_mod.Size, timeout_ms: i32) bool {
    const t = pictureSize(ctx, term, timeout_ms) orelse return false;
    // One pixel per column would be thin: stretch each column to the cell
    // width by drawing the picture at cells of its own size.
    const height_px = rows * t.cell_height;
    const columns_px = peaks.len * t.cell_width;
    const picture = wave.renderStretched(ctx.gpa, peaks, t.cell_width, height_px) catch return false;
    defer ctx.gpa.free(picture);
    renderer.render(w, .kitty, .{ .rgba = .{ .width = @intCast(columns_px), .height = height_px, .data = picture } }, .{ .columns = @intCast(peaks.len), .rows = rows }) catch return false;
    return true;
}

/// The terminal's size, if it can be sent a picture.
fn pictureSize(ctx: cli.Context, term: ?size_mod.Size, timeout_ms: i32) ?size_mod.Size {
    const t = term orelse return null;
    if (!t.cell_known) return null;
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    if (root.terminal.detect.passthroughFor(hints) != .none or hints.multiplexer != .none) return null;
    const detected = root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms }) catch return null;
    if (!require.allowed(&detected, .kitty_graphics, .{})) return null;
    return t;
}

const Spectrogram = struct {
    path: []const u8,
    seconds: f64,
    rate: u32,
    channels: u32,
    width: u32,
    rows: u32,
    normalize: bool,
    json: bool,
    picture: bool,
    term: ?size_mod.Size,
    timeout_ms: i32,
};

fn writeSpectrogram(ctx: cli.Context, spec: *const spectrum.Builder, s: Spectrogram) u8 {
    var obuf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &obuf);
    const w = &out.interface;
    emitSpectrogram(ctx, w, spec, s) catch |e| {
        if (e == error.OutOfMemory) {
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        }
        return 4;
    };
    w.flush() catch return 4;
    return 0;
}

fn emitSpectrogram(ctx: cli.Context, w: *Io.Writer, spec: *const spectrum.Builder, s: Spectrogram) !void {
    const nyquist = s.rate / 2;
    const term: ?size_mod.Size = if (s.picture and !s.json) pictureSize(ctx, s.term, s.timeout_ms) else null;
    // A picture has a level for each pixel; text and JSON one for each cell.
    const across: u32 = if (term) |t| s.width * t.cell_width else s.width;
    const down: u32 = if (term) |t| s.rows * t.cell_height else s.rows;
    const levels = try spec.grid(ctx.gpa, across, down);
    defer ctx.gpa.free(levels);
    if (s.normalize) spectrum.normalize(levels);

    if (s.json) {
        try w.writeByte('{');
        try root.pipeline.writePath(w, s.path);
        try w.print(", \"duration\": {d:.3}, \"sample_rate\": {d}, \"channels\": {d}, \"frequency_max\": {d}, \"levels\": [", .{ s.seconds, s.rate, s.channels, nyquist });
        for (0..down) |y| {
            if (y > 0) try w.writeAll(", ");
            try w.writeByte('[');
            for (levels[y * across ..][0..across], 0..) |v, x| {
                if (x > 0) try w.writeAll(", ");
                try w.print("{d:.1}", .{v});
            }
            try w.writeByte(']');
        }
        try w.writeAll("]}\n");
        return;
    }
    if (term != null) {
        const pixels = try spectrum.renderRgba(ctx.gpa, levels);
        defer ctx.gpa.free(pixels);
        try renderer.render(w, .kitty, .{ .rgba = .{ .width = across, .height = down, .data = pixels } }, .{ .columns = s.width, .rows = s.rows });
    } else {
        try spectrum.renderText(w, levels, across);
    }
    var clock_buf: [24]u8 = undefined;
    const end_label = wave.clock(&clock_buf, s.seconds);
    try w.print("\n0:00{s: >[1]}\n", .{ end_label, if (s.width > 4) s.width - 4 else 1 });
    try w.print("0 to {d:.1} kHz, bottom to top\n", .{@as(f64, @floatFromInt(nyquist)) / 1000});
}

fn number(ctx: cli.Context, text: []const u8, max: u32) ?u32 {
    const n = std.fmt.parseInt(u32, text, 10) catch 0;
    if (n < 1 or n > max) {
        getopt.usageError(ctx, "invalid number: '{s}'", .{text});
        return null;
    }
    return n;
}

test "help names every option" {
    inline for (.{ "--spectrogram", "--columns", "--rows", "--text", "--normalize", "--json", "--timeout" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}
