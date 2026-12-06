// SPDX-License-Identifier: GPL-2.0-or-later
//! icat: display images in the terminal. Thin frontend over
//! `protocol/graphics/renderer.zig`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const renderer = root.protocol.renderer;
const image = root.media.image;
const require = root.terminal.require;

/// Largest input accepted, to bound memory (the file is held whole).
const max_input_bytes = 64 * 1024 * 1024;

const help_text =
    \\Usage: icat [OPTION]... FILE...
    \\       icat --clear
    \\Display images in the terminal. FILE '-' reads standard input.
    \\
    \\Supported files: PNG, JPEG, GIF (first frame), BMP, QOI and netpbm. PNG is sent
    \\to the terminal as is; the others are decoded first.
    \\
    \\  -p, --protocol=NAME   auto (default), kitty, sixel, iterm2 or ansi. Only
    \\                          kitty is implemented. An explicit choice is never
    \\                          replaced by another protocol.
    \\  -w, --width=COLS      display width in terminal columns
    \\  -H, --height=ROWS     display height in terminal rows
    \\                          (one of the two keeps the aspect ratio)
    \\  -n, --natural         do not shrink large images to fit the terminal
    \\      --transmit=HOW    how pixels reach the terminal: auto (default; PNG files
    \\                          are sent as they are, others decoded first) or raw
    \\                          (always decode and send raw RGBA pixels, which helps
    \\                          to tell a terminal's PNG path from its pixel path)
    \\
    \\Without -w, -H or -n, an image larger than the terminal is shrunk to fit,
    \\keeping its aspect ratio; smaller images are shown at their own size.
    \\      --clear           remove all images shown by the terminal
    \\  -t, --timeout=MS      terminal detection timeout (1-60000, default 500)
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Exit status: 0 success; 1 a file could not be shown; 2 usage error;
    \\4 terminal or output I/O error; 5 the required protocol is unavailable
    \\or not implemented.
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var requested: ?renderer.Backend = null;
    var options: renderer.Options = .{};
    var clear_only = false;
    var natural = false;
    var force_raw = false;
    var timeout_ms: i32 = 500;

    var p = getopt.Parser.init(ctx, "p:w:H:nt:", &.{
        .{ .name = "protocol", .arg = .required, .id = 'p' },
        .{ .name = "width", .arg = .required, .id = 'w' },
        .{ .name = "height", .arg = .required, .id = 'H' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
        .{ .name = "natural", .id = 'n' },
        .{ .name = "clear", .id = 1100 },
        .{ .name = "transmit", .arg = .required, .id = 1101 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "icat (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'p' => {
                if (std.mem.eql(u8, o.arg.?, "auto")) {
                    requested = null;
                } else requested = renderer.Backend.parse(o.arg.?) orelse {
                    getopt.usageError(ctx, "invalid protocol: '{s}' (use auto, kitty, sixel, iterm2 or ansi)", .{o.arg.?});
                    return 2;
                };
            },
            'w', 'H' => {
                const n = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                if (n == 0 or n > 10000) {
                    getopt.usageError(ctx, "invalid size: '{s}'", .{o.arg.?});
                    return 2;
                }
                if (o.id == 'w') options.columns = n else options.rows = n;
            },
            't' => {
                const ms = std.fmt.parseInt(i32, o.arg.?, 10) catch 0;
                if (ms < 1 or ms > 60000) {
                    getopt.usageError(ctx, "invalid timeout: '{s}'", .{o.arg.?});
                    return 2;
                }
                timeout_ms = ms;
            },
            'n' => natural = true,
            1100 => clear_only = true,
            1101 => {
                if (std.mem.eql(u8, o.arg.?, "auto")) {
                    force_raw = false;
                } else if (std.mem.eql(u8, o.arg.?, "raw")) {
                    force_raw = true;
                } else {
                    getopt.usageError(ctx, "invalid transmit mode: '{s}' (use auto or raw)", .{o.arg.?});
                    return 2;
                }
            },
            else => unreachable,
        },
    };
    const files = p.operands.items;
    if (clear_only and files.len != 0) {
        getopt.usageError(ctx, "--clear takes no files", .{});
        return 2;
    }
    if (!clear_only and files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }

    // Graphics escape codes belong on a terminal; writing them into a file or
    // pipe is almost never intended. An explicit --protocol is the opt-in.
    const stdout_tty = Io.File.stdout().isTty(ctx.io) catch false;
    if (!stdout_tty and requested == null) {
        cli.warn(ctx, "standard output is not a terminal; use --protocol to write graphics anyway", .{});
        return 4;
    }

    // Decide the protocol before touching any file or writing any byte, so an
    // unusable terminal fails fast and cleanly.
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    const detected = root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms }) catch |e| switch (e) {
        error.Interrupted => return 130,
        // No /dev/tty: all unknown. Fine for an explicit choice; auto will refuse below.
        error.NoTerminal, error.Unsupported => root.terminal.capabilities.Capabilities{ .hints = hints },
        error.ReadFailed, error.WriteFailed => {
            cli.warn(ctx, "terminal I/O failed while detecting capabilities", .{});
            return 4;
        },
    };

    const backend: renderer.Backend = switch (renderer.select(&detected, requested)) {
        .backend => |b| b,
        .unavailable => |proto| {
            if (requested == null and !detected.answered) {
                cli.warn(ctx, "the terminal did not answer capability queries, so no graphics protocol could be confirmed; use --protocol kitty to try anyway", .{});
                return require.exit_unsupported_protocol;
            }
            if (require.require(ctx, &detected, proto, .{ .allow_unknown = requested != null })) |code| return code;
            unreachable;
        },
        .not_implemented => |b| {
            if (requested != null)
                cli.warn(ctx, "the {s} backend is not implemented yet (only kitty is)", .{b.name()})
            else
                cli.warn(ctx, "this terminal supports {s}, but icat only implements kitty graphics so far", .{b.name()});
            return require.exit_unsupported_protocol;
        },
    };
    // Inside tmux every graphics command is wrapped so it reaches the real
    // terminal (needs `set -g allow-passthrough on`). screen is not supported.
    options.passthrough = root.terminal.detect.passthroughFor(detected.hints);
    if (detected.hints.multiplexer == .screen)
        cli.warn(ctx, "warning: inside GNU screen, which does not pass graphics through; the image will probably not appear", .{});

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;

    if (clear_only) {
        renderer.clear(w, backend, options.passthrough) catch return 4;
        w.flush() catch return 4;
        return 0;
    }

    // Fit large images to the terminal unless the user chose a size or opted out.
    const term_size = root.terminal.size.query(Io.File.stdout());
    const fitter: Fitter = .{
        .base = options,
        .term = if (natural or options.columns != null or options.rows != null) null else term_size,
        .tmux = options.passthrough == .tmux,
        .cells = term_size orelse .{ .cols = 80, .rows = 24, .cell_width = root.terminal.size.default_cell_width, .cell_height = root.terminal.size.default_cell_height, .cell_known = false },
    };

    var status: u8 = 0;
    for (files) |path| {
        const data = readInput(ctx, path) orelse {
            status = 1;
            continue;
        };
        defer ctx.gpa.free(data);

        const fmt = image.format.sniff(data) orelse {
            cli.warn(ctx, "{s}: not a recognised image format", .{path});
            status = 1;
            continue;
        };
        const png_size = if (fmt == .png) image.format.pngSize(data) catch null else null;
        var plan: Plan = if (png_size) |sz| fitter.plan(sz.width, sz.height) else .{ .options = options, .newlines = 1 };
        const sent: renderer.RenderError!void = if (force_raw)
            error.UnsupportedFormat
        else
            renderer.render(w, backend, .{ .file = .{ .data = data, .format = fmt } }, plan.options);
        sent catch |e| switch (e) {
            // The backend cannot use this container as it is: decode it.
            error.UnsupportedFormat => {
                plan = showDecoded(ctx, w, backend, fitter, path, fmt, data) orelse {
                    status = 1;
                    continue;
                };
            },
            error.InvalidImage => {
                cli.warn(ctx, "{s}: damaged or truncated {s} file", .{ path, fmt.name() });
                status = 1;
                continue;
            },
            error.InvalidOptions => {
                cli.warn(ctx, "invalid display options", .{});
                return 2;
            },
            error.WriteFailed => return 4,
        };
        // Normally one newline after the image. Inside tmux the cursor was
        // not moved by the terminal, so move it past the image's rows.
        var i: u32 = 0;
        while (i < plan.newlines) : (i += 1) w.writeAll("\n") catch return 4;
        w.flush() catch return 4;
    }
    return status;
}

/// How to show one image: the renderer options and how many newlines to
/// write afterwards.
const Plan = struct { options: renderer.Options, newlines: u32 };

/// Chooses display options per image: the user's own, or a size that fits the
/// terminal when the picture is larger than it. Inside tmux it also states the
/// exact size in cells and keeps the terminal's cursor still, because tmux
/// cannot tell how tall the image is and must be moved past it explicitly.
const Fitter = struct {
    base: renderer.Options,
    /// Null disables fitting (user chose a size, `--natural`, or the size is unknown).
    term: ?root.terminal.size.Size,
    tmux: bool,
    /// Terminal size used for cell arithmetic inside tmux (a guess if unknown).
    cells: root.terminal.size.Size,

    fn plan(f: Fitter, width: u32, height: u32) Plan {
        var o = f.base;
        if (f.term) |term| if (root.terminal.size.fit(term, width, height)) |c| {
            o.columns = c.cols;
            o.rows = c.rows;
        };
        if (!f.tmux) return .{ .options = o, .newlines = 1 };
        const c = root.terminal.size.fillCells(f.cells, width, height, o.columns, o.rows);
        o.columns = c.cols;
        o.rows = c.rows;
        o.keep_cursor = true;
        return .{ .options = o, .newlines = c.rows };
    }
};

/// Decode `data` and render the pixels. Prints a diagnostic and returns null
/// when the image cannot be shown; otherwise how it was shown.
fn showDecoded(ctx: cli.Context, w: *Io.Writer, backend: renderer.Backend, fitter: Fitter, path: []const u8, fmt: image.format.Format, data: []const u8) ?Plan {
    const decoded = image.decode.decode(ctx.gpa, data) catch |e| {
        switch (e) {
            error.Unsupported => if (fmt == .webp)
                cli.warn(ctx, "{s}: WebP images are not supported (no decoder)", .{path})
            else
                cli.warn(ctx, "{s}: cannot decode this {s} file (damaged or an unsupported variant)", .{ path, fmt.name() }),
            error.TooBig => cli.warn(ctx, "{s}: image is larger than {d} megapixels", .{ path, image.decode.max_pixels / 1_000_000 }),
            error.OutOfMemory => cli.warn(ctx, "{s}: out of memory while decoding", .{path}),
        }
        return null;
    };
    // Photos taken with the camera turned carry the turn in EXIF.
    const turn = if (image.exif.read(data, fmt)) |x| x.orientation else null;
    const upright = image.orient.apply(ctx.gpa, decoded, turn) catch {
        decoded.deinit(ctx.gpa);
        cli.warn(ctx, "{s}: out of memory while turning the image upright", .{path});
        return null;
    };
    defer upright.deinit(ctx.gpa);
    const plan = fitter.plan(@intCast(upright.width), @intCast(upright.height));
    renderer.render(w, backend, .{ .rgba = .{
        .width = @intCast(upright.width),
        .height = @intCast(upright.height),
        .data = upright.rgba,
    } }, plan.options) catch |e| {
        cli.warn(ctx, "{s}: cannot display: {s}", .{ path, @errorName(e) });
        return null;
    };
    return plan;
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
