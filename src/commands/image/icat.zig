// SPDX-License-Identifier: GPL-2.0-or-later
//! icat: display images in the terminal. Thin frontend over
//! `protocol/graphics/renderer.zig`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const renderer = root.protocol.renderer;
const image = root.media.image;
const require = root.terminal.require;
const transfer = root.terminal.transfer;

/// The colour put behind see-through parts (`--background`); with one set,
/// every picture is decoded, so a PNG is not sent as the file.
var fill: ?[3]u8 = null;

/// Largest input accepted, to bound memory (the file is held whole).
const max_input_bytes = 64 * 1024 * 1024;

const help_text =
    \\Usage: icat [OPTION]... FILE...
    \\       icat --clear
    \\Display images in the terminal. FILE '-' reads standard input.
    \\
    \\Supported files: PNG, JPEG, GIF (first frame), BMP, QOI, netpbm and SVG. PNG is
    \\sent to the terminal as is; the others are decoded first. SVG is drawn by
    \\rsvg-convert, resvg, inkscape or magick, whichever is installed.
    \\
    \\  -p, --protocol=NAME   auto (default), kitty, iterm2, sixel or ansi
    \\                          (characters). auto takes the best the terminal
    \\                          has; an explicit choice is never replaced.
    \\  -w, --width=COLS      display width in terminal columns
    \\  -H, --height=ROWS     display height in terminal rows
    \\                          (one of the two keeps the aspect ratio)
    \\  -b, --background=HEX  fill see-through parts with this colour (#rrggbb), so
    \\                          that transparent pictures can be seen
    \\  -n, --natural         do not shrink large images to fit the terminal
    \\  -g, --grid           show the images as a contact sheet of thumbnails
    \\                          instead of one by one, with a numbered list of the
    \\                          names under each sheet
    \\      --cols=N          thumbnails per row (default: as many as fit)
    \\      --thumb=PX        thumbnail size in pixels (16-1024, default 160)
    \\      --files-from=F    also read file names from F ('-' is standard input),
    \\                          one per line, or NUL separated with -0
    \\  -0, --null            file names read with --files-from end with NUL
    \\      --transmit=HOW    how pixels reach the terminal: auto (default; PNG files
    \\                          are sent as they are, others decoded first) or raw
    \\                          (always decode and send raw RGBA pixels, which helps
    \\                          to tell a terminal's PNG path from its pixel path)
    \\      --medium=HOW      how decoded pixels travel: auto (default; shared memory
    \\                          if the terminal reads it, zlib over SSH, else
    \\                          inline), inline, zlib or shm. An explicit choice
    \\                          the terminal cannot take is an error.
    \\
    \\Without -w, -H or -n, an image larger than the terminal is shrunk to fit,
    \\keeping its aspect ratio; smaller images are shown at their own size.
    \\      --clear           remove all images shown by the terminal
    \\  -t, --timeout=MS      terminal detection timeout (1-60000, default 500)
    \\      --json-in         files from JSON records on stdin
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Exit status: 0 success; 1 a file could not be shown; 2 usage error;
    \\4 terminal or output I/O error; 5 the protocol asked for is unavailable.
    \\
    \\Examples:
    \\  icat photo.png
    \\  icat -w 60 a.png b.png
    \\  icat -b '#ffffff' logo.svg
    \\  curl -s https://example.org/x.png | icat -
    \\
    \\See icat(1) in the manual (man icat).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var requested: ?renderer.Backend = null;
    var options: renderer.Options = .{};
    var clear_only = false;
    var natural = false;
    var force_raw = false;
    var medium: transfer.Request = .auto;
    var grid = false;
    var nul_list = false;
    var grid_cols: ?u32 = null;
    var thumb_px: u32 = 160;
    var files_from: ?[]const u8 = null;
    var timeout_ms: i32 = 500;

    var json_in = false;
    var p = getopt.Parser.init(ctx, "hp:w:H:nt:g0b:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "protocol", .arg = .required, .id = 'p' },
        .{ .name = "width", .arg = .required, .id = 'w' },
        .{ .name = "height", .arg = .required, .id = 'H' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
        .{ .name = "natural", .id = 'n' },
        .{ .name = "background", .arg = .required, .id = 'b' },
        .{ .name = "clear", .id = 1100 },
        .{ .name = "transmit", .arg = .required, .id = 1101 },
        .{ .name = "medium", .arg = .required, .id = 1105 },
        .{ .name = "grid", .id = 'g' },
        .{ .name = "null", .id = '0' },
        .{ .name = "cols", .arg = .required, .id = 1102 },
        .{ .name = "thumb", .arg = .required, .id = 1103 },
        .{ .name = "files-from", .arg = .required, .id = 1104 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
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
            'b' => fill = image.convert.parseColour(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid colour: '{s}' (use #rrggbb)", .{o.arg.?});
                return 2;
            },
            'g' => grid = true,
            '0' => nul_list = true,
            1102, 1103 => {
                const n = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                const lo: u32 = if (o.id == 1102) 1 else 16;
                const hi: u32 = if (o.id == 1102) 1000 else 1024;
                if (n < lo or n > hi) {
                    getopt.usageError(ctx, "invalid value: '{s}'", .{o.arg.?});
                    return 2;
                }
                if (o.id == 1102) grid_cols = n else thumb_px = n;
            },
            1104 => files_from = o.arg.?,
            1100 => clear_only = true,
            1105 => medium = transfer.Request.parse(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid medium: '{s}' (use auto, inline, zlib or shm)", .{o.arg.?});
                return 2;
            },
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
    var name_list: std.ArrayList([]const u8) = .empty;
    defer name_list.deinit(ctx.gpa);
    if (json_in and files_from != null) {
        getopt.usageError(ctx, "--json-in and --files-from exclude each other", .{});
        return 2;
    }
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const given = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{})) {
        .files => |list| list,
        .exit => |code| return code,
    };
    name_list.appendSlice(ctx.gpa, given) catch return 4;
    var list_data: ?[]u8 = null;
    defer if (list_data) |d| ctx.gpa.free(d);
    if (files_from) |from| {
        list_data = readInput(ctx, from);
        const data = list_data orelse return 1;
        var parts = std.mem.splitScalar(u8, data, if (nul_list) 0 else '\n');
        while (parts.next()) |name| {
            if (name.len == 0) continue;
            name_list.append(ctx.gpa, name) catch return 4;
        }
    }
    const files = name_list.items;
    if (grid and (options.columns != null or options.rows != null)) {
        getopt.usageError(ctx, "--grid cannot be combined with --width or --height (use --thumb)", .{});
        return 2;
    }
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
        safe_text.warn(ctx, "standard output is not a terminal; use --protocol to write graphics anyway", .{});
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
            safe_text.warn(ctx, "terminal I/O failed while detecting capabilities", .{});
            return 4;
        },
    };

    const backend: renderer.Backend = switch (renderer.select(&detected, requested)) {
        .backend => |b| b,
        .unavailable => |proto| {
            if (require.require(ctx, &detected, proto, .{ .allow_unknown = true })) |code| return code;
            unreachable;
        },
    };
    // Inside tmux every graphics command is wrapped so it reaches the real
    // terminal (needs `set -g allow-passthrough on`). screen is not supported.
    // The other protocols cannot be wrapped; characters need no wrapping.
    options.passthrough = if (backend == .kitty) root.terminal.detect.passthroughFor(detected.hints) else .none;
    if (backend == .kitty and detected.hints.multiplexer == .screen)
        safe_text.warn(ctx, "warning: inside GNU screen, which does not pass graphics through; the image will probably not appear", .{});

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;

    if (clear_only) {
        renderer.clear(w, backend, options.passthrough) catch return 4;
        w.flush() catch return 4;
        return 0;
    }

    // Whether the terminal's replies can be read: it must answer, in order
    // (not through a multiplexer), and be our own output.
    const watch = stdout_tty and detected.answered and options.passthrough == .none and detected.hints.multiplexer == .none and backend == .kitty;
    const method: transfer.Method = if (backend != .kitty) .inline_data else transfer.chooseOnTerminal(ctx.io, ctx.gpa, medium, detected.hints.ssh, watch, timeout_ms) catch |e| switch (e) {
        error.Interrupted => return 130,
        else => {
            safe_text.warn(ctx, "terminal I/O failed while trying the transfer medium", .{});
            return 4;
        },
    } orelse {
        safe_text.warn(ctx, "the terminal cannot take pictures through the requested medium", .{});
        return require.exit_unsupported_protocol;
    };

    // Fit large images to the terminal unless the user chose a size or opted out.
    const term_size = root.terminal.size.query(Io.File.stdout());
    options.gpa = ctx.gpa;
    options.colors = renderer.colorsFor(detected.hints);
    if (term_size) |t| {
        options.cell_width = t.cell_width;
        options.cell_height = t.cell_height;
    }
    var fitter: Fitter = .{
        .base = options,
        .term = if (natural or options.columns != null or options.rows != null) null else term_size,
        .tmux = options.passthrough == .tmux,
        .cells = term_size orelse .{ .cols = 80, .rows = 24, .cell_width = root.terminal.size.default_cell_width, .cell_height = root.terminal.size.default_cell_height, .cell_known = false },
    };

    // Sheets are not waited for, so a shared memory object could not be
    // removed safely: they go inline.
    if (grid) return showGrid(ctx, w, backend, fitter, term_size, files, thumb_px, grid_cols, if (method == .shared_memory) .inline_data else method);

    // An id that differs from run to run: the terminal replaces a picture that
    // has the same id as a new one, so a fixed id would make a second run wipe
    // the pictures an earlier run left on the screen.
    const id_base = root.terminal.picture_id.forThisRun(ctx.io);
    var picture_n: u32 = 0;

    var status: u8 = 0;
    for (files) |path| {
        const data = readInput(ctx, path) orelse {
            status = 1;
            continue;
        };
        defer ctx.gpa.free(data);

        const fmt = image.format.sniff(data) orelse {
            safe_text.warn(ctx, "{s}: not a recognised image format", .{path});
            status = 1;
            continue;
        };
        const reply_id: ?u32 = if (watch) id_base + (picture_n % root.terminal.picture_id.span_per_run) else null;
        picture_n +%= 1;
        options.reply_id = reply_id;
        fitter.base.reply_id = reply_id;
        const png_size = if (fmt == .png) image.format.pngSize(data) catch null else null;
        // iTerm2 is given a JPEG as it is, and sizes it itself unless told: the
        // size the file's header names plans it like a PNG.
        const planned = png_size orelse if (backend == .iterm2 and fmt == .jpeg) blk: {
            const got = image.info.read(data) orelse break :blk null;
            break :blk image.format.Size{ .width = got.width, .height = got.height };
        } else null;
        var plan: Plan = if (planned) |sz| fitter.plan(sz.width, sz.height) else .{ .options = options, .newlines = 1 };
        // A PNG goes to the terminal as the file only when the terminal will
        // not have to scale it down and it is not huge: some terminals refuse
        // big PNGs (dkconsole: over 40 megapixels), and decoding a large one
        // is the terminal's work. Raw pixels are not decoded by the terminal.
        // A terminal that said it cannot take PNG data gets raw pixels.
        // An animation goes to iTerm2 as its first picture, not whole.
        const as_file = !force_raw and fill == null and !(backend == .iterm2 and fmt == .gif) and (backend != .kitty or detected.graphics.kitty_png != .unsupported) and
            if (png_size) |sz| pngFitsAsFile(fitter, sz) else true;
        // Holds a compressed copy or a shared memory object until the
        // terminal has answered.
        var held: ?transfer.Prepared = null;
        defer if (held) |*h| h.deinit(ctx.io, ctx.gpa);
        const sent: renderer.RenderError!void = if (!as_file)
            error.UnsupportedFormat
        else
            renderer.render(w, backend, .{ .file = .{ .data = data, .format = fmt } }, plan.options);
        sent catch |e| switch (e) {
            // The backend cannot use this container as it is: decode it.
            error.UnsupportedFormat => {
                plan = showDecoded(ctx, w, backend, fitter, path, fmt, data, method, &held) orelse {
                    status = 1;
                    continue;
                };
            },
            error.InvalidImage => {
                safe_text.warn(ctx, "{s}: damaged or truncated {s} file", .{ path, fmt.name() });
                status = 1;
                continue;
            },
            error.InvalidOptions => {
                safe_text.warn(ctx, "invalid display options", .{});
                return 2;
            },
            error.OutOfMemory => {
                safe_text.warn(ctx, "{s}: out of memory", .{path});
                status = 1;
                continue;
            },
            error.WriteFailed => return 4,
        };
        w.flush() catch return 4;
        // The answer returns as soon as the terminal has taken the picture.
        // Wait longer before removing a shared memory object it may not have
        // opened yet.
        const wait_ms = if (held != null and held.?.method == .shared_memory) @max(timeout_ms, 5000) else timeout_ms;
        var why_buf: [256]u8 = undefined;
        if (reply_id) |id| if (transfer.refusal(ctx.io, id, wait_ms, &why_buf)) |why| {
            safe_text.warn(ctx, "{s}: the terminal refused the picture{s}{s}", .{ path, if (why.len > 0) ": " else "", why });
            status = 1;
            // Remove what this run stored under its own id, and nothing else.
            root.protocol.kitty_graphics.writeDeleteImage(w, id, true, .none) catch return 4;
            w.flush() catch return 4;
            continue;
        };
        // Normally one newline after the image. Inside tmux the cursor was
        // not moved by the terminal, so move it past the image's rows.
        var i: u32 = 0;
        while (i < plan.newlines) : (i += 1) w.writeAll("\n") catch return 4;
        w.flush() catch return 4;
    }
    return status;
}

/// Most pixels sent as raw RGBA for one picture.
const max_raw_pixels: u64 = 8_000_000;

/// Largest PNG sent as the file itself, in pixels.
const max_png_file_pixels: u64 = 8_000_000;

/// Whether a PNG of size `sz` can be handed to the terminal as it is: small
/// enough, and not larger than the terminal would show it (the terminal would
/// have to scale it; shrinking here sends far less).
fn pngFitsAsFile(fitter: Fitter, sz: image.format.Size) bool {
    if (@as(u64, sz.width) * sz.height > max_png_file_pixels) return false;
    if (fitter.term) |t| if (root.terminal.size.fit(t, sz.width, sz.height) != null) return false;
    return true;
}

/// `--grid`: decode every file, shrink it to a thumbnail and draw them on
/// contact sheets that fit the terminal, with a numbered list of names under
/// each sheet. Returns the exit status.
fn showGrid(ctx: cli.Context, w: *Io.Writer, backend: renderer.Backend, fitter: Fitter, term: ?root.terminal.size.Size, files: []const []const u8, thumb_px: u32, cols: ?u32, method: transfer.Method) u8 {
    const sheet = image.contact_sheet;
    const gap: u32 = 12;
    const cells = fitter.cells;
    // Pixels available: the terminal width, and all rows but two for the list.
    const avail_w = cells.cols * cells.cell_width;
    const avail_h = @max(1, cells.rows -| 2) * cells.cell_height;
    _ = term;
    const layout = sheet.plan(avail_w, avail_h, thumb_px, gap, cols, @intCast(@min(files.len, 1 << 20)));
    var status: u8 = 0;
    var start: usize = 0;
    while (start < files.len) {
        const batch = files[start..@min(files.len, start + layout.capacity())];
        const px = sheet.canvas(ctx.gpa, layout) catch {
            safe_text.warn(ctx, "out of memory", .{});
            return 4;
        };
        defer ctx.gpa.free(px);
        var used: u32 = 0;
        var names: std.ArrayList(usize) = .empty;
        defer names.deinit(ctx.gpa);
        for (batch, 0..) |path, k| {
            const thumb = makeThumb(ctx, path, thumb_px) orelse {
                status = 1;
                continue;
            };
            defer ctx.gpa.free(thumb.rgba);
            sheet.blit(layout, px, used, thumb.rgba, thumb.width, thumb.height);
            names.append(ctx.gpa, start + k) catch return 4;
            used += 1;
        }
        if (used > 0) {
            const rows_used = (used + layout.cols - 1) / layout.cols;
            // Only the rows in use are sent.
            const full: sheet.Layout = .{ .thumb = layout.thumb, .gap = layout.gap, .cols = layout.cols, .rows = rows_used };
            const bytes = px[0 .. @as(usize, full.width()) * full.height() * 4];
            const plan = fitter.plan(full.width(), full.height());
            var ready = transfer.Prepared.init(ctx.io, ctx.gpa, method, full.width(), full.height(), bytes);
            defer ready.deinit(ctx.io, ctx.gpa);
            renderer.render(w, backend, ready.image(), plan.options) catch return 4;
            var n: u32 = 0;
            while (n < plan.newlines) : (n += 1) w.writeAll("\n") catch return 4;
            for (names.items, 1..) |idx, num| {
                w.print("{d:>3}  ", .{num}) catch return 4;
                image.info.writeSafe(w, files[idx]) catch return 4;
                w.writeByte('\n') catch return 4;
            }
        }
        w.flush() catch return 4;
        start += batch.len;
    }
    return status;
}

const Thumb = struct { rgba: []u8, width: u32, height: u32 };

/// Decode `path` and shrink it to fit `edge` x `edge`; null (after a
/// diagnostic) when that is not possible.
fn makeThumb(ctx: cli.Context, path: []const u8, edge: u32) ?Thumb {
    const data = readInput(ctx, path) orelse return null;
    defer ctx.gpa.free(data);
    const fmt = image.format.sniff(data) orelse {
        safe_text.warn(ctx, "{s}: not a recognised image format", .{path});
        return null;
    };
    const decoded = image.decode.decode(ctx.gpa, data) catch {
        safe_text.warn(ctx, "{s}: cannot decode this {s} file", .{ path, fmt.name() });
        return null;
    };
    const turn = if (image.exif.read(data, fmt)) |x| x.orientation else null;
    const upright = image.orient.apply(ctx.gpa, decoded, turn) catch {
        decoded.deinit(ctx.gpa);
        safe_text.warn(ctx, "{s}: out of memory", .{path});
        return null;
    };
    defer upright.deinit(ctx.gpa);
    if (fill) |colour| image.convert.flatten(upright.rgba, colour);
    const sw: u32 = @intCast(upright.width);
    const sh: u32 = @intCast(upright.height);
    const size = image.scale.fit(sw, sh, edge, edge);
    const px = image.scale.shrink(ctx.gpa, upright.rgba, sw, sh, size.width, size.height) catch {
        safe_text.warn(ctx, "{s}: out of memory", .{path});
        return null;
    };
    return .{ .rgba = px, .width = size.width, .height = size.height };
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
            if (!f.tmux) {
                const side = root.terminal.size.oneSide(width, height, c, term.cell_width, term.cell_height, term.cell_known);
                o.columns = side.columns;
                o.rows = side.rows;
            }
        };
        if (!f.tmux) {
            // Both sides asked for: a box to fit the picture into, not a shape
            // to stretch it to.
            if (f.term) |term| if (o.columns) |cols| if (o.rows) |rows| {
                const side = root.terminal.size.oneSide(width, height, .{ .cols = cols, .rows = rows }, term.cell_width, term.cell_height, term.cell_known);
                o.columns = side.columns;
                o.rows = side.rows;
            };
            return .{ .options = o, .newlines = 1 };
        }
        const c = root.terminal.size.fillCells(f.cells, width, height, o.columns, o.rows);
        o.columns = c.cols;
        o.rows = c.rows;
        o.keep_cursor = true;
        return .{ .options = o, .newlines = c.rows };
    }
};

/// Decode `data` and render the pixels. Prints a diagnostic and returns null
/// when the image cannot be shown; otherwise how it was shown.
fn showDecoded(ctx: cli.Context, w: *Io.Writer, backend: renderer.Backend, fitter: Fitter, path: []const u8, fmt: image.format.Format, data: []const u8, method: transfer.Method, held: *?transfer.Prepared) ?Plan {
    const decoded = image.decode.decode(ctx.gpa, data) catch |e| {
        switch (e) {
            error.Unsupported => if (fmt == .webp)
                safe_text.warn(ctx, "{s}: reading WebP needs ffmpeg (animated WebP cannot be read)", .{path})
            else
                safe_text.warn(ctx, "{s}: cannot decode this {s} file (damaged or an unsupported variant)", .{ path, fmt.name() }),
            error.TooBig => safe_text.warn(ctx, "{s}: image is larger than {d} megapixels", .{ path, image.decode.max_pixels / 1_000_000 }),
            error.OutOfMemory => safe_text.warn(ctx, "{s}: out of memory while decoding", .{path}),
        }
        return null;
    };
    // Photos taken with the camera turned carry the turn in EXIF.
    const turn = if (image.exif.read(data, fmt)) |x| x.orientation else null;
    const upright = image.orient.apply(ctx.gpa, decoded, turn) catch {
        decoded.deinit(ctx.gpa);
        safe_text.warn(ctx, "{s}: out of memory while turning the image upright", .{path});
        return null;
    };
    defer upright.deinit(ctx.gpa);
    if (fill) |colour| image.convert.flatten(upright.rgba, colour);
    const plan = fitter.plan(@intCast(upright.width), @intCast(upright.height));
    // Send no more pixels than the picture will occupy on screen.
    var px_w: u32 = @intCast(upright.width);
    var px_h: u32 = @intCast(upright.height);
    var px_data: []const u8 = upright.rgba;
    var small: ?[]u8 = null;
    defer if (small) |b| ctx.gpa.free(b);
    if (fitter.term) |term| if (term.cell_known) if (root.terminal.size.fit(term, px_w, px_h)) |c| {
        const box_w = c.cols * term.cell_width;
        const box_h = c.rows * term.cell_height;
        if (px_w > box_w or px_h > box_h) {
            const sz = image.scale.fit(px_w, px_h, box_w, box_h);
            if (sz.width > 0 and sz.height > 0 and sz.width < px_w) {
                if (image.scale.shrink(ctx.gpa, upright.rgba, px_w, px_h, sz.width, sz.height)) |b| {
                    small = b;
                    px_data = b;
                    px_w = sz.width;
                    px_h = sz.height;
                } else |_| {}
            }
        }
    };
    // Never send more than a screen could use, however the size was chosen.
    if (@as(u64, px_w) * px_h > max_raw_pixels) {
        const scale: f64 = @sqrt(@as(f64, @floatFromInt(max_raw_pixels)) / (@as(f64, @floatFromInt(px_w)) * @as(f64, @floatFromInt(px_h))));
        const nw: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(px_w)) * scale)));
        const nh: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(px_h)) * scale)));
        if (image.scale.shrink(ctx.gpa, px_data, px_w, px_h, nw, nh)) |b| {
            if (small) |old| ctx.gpa.free(old);
            small = b;
            px_data = b;
            px_w = nw;
            px_h = nh;
        } else |_| {}
    }
    // `held` may borrow `px_data` for inline data only, which is written out
    // before this returns; the other methods keep their own copy.
    held.* = transfer.Prepared.init(ctx.io, ctx.gpa, method, px_w, px_h, px_data);
    renderer.render(w, backend, held.*.?.image(), plan.options) catch |e| {
        safe_text.warn(ctx, "{s}: cannot display: {s}", .{ path, @errorName(e) });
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
                error.StreamTooLong => safe_text.warn(ctx, "standard input: larger than {d} MiB", .{max_input_bytes >> 20}),
                else => safe_text.warn(ctx, "standard input: read failed", .{}),
            }
            return null;
        };
    }
    return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(max_input_bytes)) catch |e| {
        switch (e) {
            error.StreamTooLong => safe_text.warn(ctx, "{s}: larger than {d} MiB", .{ path, max_input_bytes >> 20 }),
            error.FileNotFound => safe_text.warn(ctx, "{s}: no such file", .{path}),
            else => safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) }),
        }
        return null;
    };
}
