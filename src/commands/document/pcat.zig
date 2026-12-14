// SPDX-License-Identifier: GPL-2.0-or-later
//! pcat: print the pages of PDF files to the terminal, as pictures or as
//! text. Frontend over `media/document`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const document = root.media.document;
const input = document.input;
const raster = document.raster;
const renderer = root.protocol.renderer;
const require = root.terminal.require;
const transfer = root.terminal.transfer;
const size = root.terminal.size;

const help_text =
    \\Usage: pcat [OPTION]... FILE...
    \\Print the pages of PDF files: as pictures on a terminal with Kitty, iTerm2
    \\or Sixel graphics, otherwise (also in a pipe) as text. EPUB books are
    \\always text, with chapters in place of pages. FILE '-' reads standard
    \\input.
    \\
    \\  -p, --pages=RANGE     only these pages: N, N-M, N- or -M
    \\  -t, --text            print text even where pictures could be shown
    \\  -f, --fit-width       make each page as wide as the terminal
    \\                          (default: the whole page fits on the screen)
    \\  -w, --width=COLS      make each page COLS columns wide
    \\      --protocol=NAME   auto (default), kitty, iterm2, sixel or ansi (pictures
    \\                          made of characters). Naming one also writes
    \\                          pictures into a pipe or file.
    \\      --medium=NAME     how picture data is sent: auto (default), inline,
    \\                          zlib or shm
    \\      --timeout=MS      terminal detection timeout (1-60000, default 500)
    \\      --password=PW     password of encrypted files (visible to other
    \\                          users in the process list)
    \\      --password-file=F read the password from the first line of F
    \\      --json-in         files from JSON records on stdin
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\In text, pages are separated by a blank line on a terminal and end with a
    \\form feed otherwise.
    \\
    \\Exit status: 0 success; 1 a file or page could not be shown; 2 usage
    \\error; 4 terminal or output I/O error; 5 the protocol asked for is
    \\unavailable.
    \\
    \\Examples:
    \\  pcat -p1 manual.pdf
    \\  pcat --text -p3-5 manual.pdf | less
    \\
    \\See pcat(1) in the manual (man pcat).
    \\
;

/// How pictures are laid out and sent.
const Pictures = struct {
    backend: renderer.Backend = .kitty,
    colors: renderer.ansi.Colors = .palette,
    passthrough: root.protocol.passthrough.Mode,
    method: transfer.Method,
    /// Whether the terminal's replies can be read.
    watch: bool,
    term: size.Size,
    /// Columns chosen with --width.
    width: ?u32,
    fit_width: bool,
    id: u32,
    shown: u32 = 0,

    fn columns(s: Pictures) u32 {
        return s.width orelse s.term.cols;
    }

    /// Rows a whole page may take, leaving one for the prompt; 0 when only
    /// the width counts.
    fn rows(s: Pictures) u32 {
        if (s.fit_width or s.width != null) return 0;
        return @max(1, s.term.rows -| 1);
    }

    fn bounds(s: Pictures) raster.Bounds {
        return .{ .width = s.columns() * s.term.cell_width, .height = s.rows() * s.term.cell_height };
    }

    /// The size on screen of a page drawn as `width` by `height` pixels. One
    /// side is given, so that the terminal keeps the proportions.
    fn options(s: Pictures, width: u32, height: u32) struct { renderer.Options, u32 } {
        var o: renderer.Options = .{ .passthrough = s.passthrough, .colors = s.colors, .cell_width = s.term.cell_width, .cell_height = s.term.cell_height };
        // These two show the page at the size it was drawn.
        if (s.backend == .sixel or s.backend == .ansi) return .{ o, 1 };
        const box = s.bounds();
        const tall = box.height > 0 and @as(u64, height) * box.width > @as(u64, width) * box.height;
        if (tall) o.rows = s.rows() else o.columns = s.columns();
        if (s.passthrough != .tmux) return .{ o, 1 };
        // tmux cannot tell how tall a picture is: give both sides and move
        // past it ourselves.
        const c = size.fillCells(s.term, width, height, o.columns, o.rows);
        o.columns = c.cols;
        o.rows = c.rows;
        o.keep_cursor = true;
        return .{ o, c.rows };
    }
};

const Run = struct {
    ctx: cli.Context,
    w: *Io.Writer,
    password: []const u8,
    range: document.search.Range,
    stdout_tty: bool,
    timeout_ms: i32,
    pictures: ?Pictures,
    /// Whether anything has been printed, so text can be spaced.
    printed: bool = false,
    trouble: bool = false,

    fn file(r: *Run, path: []const u8) error{Output}!void {
        const bytes = input.read(r.ctx, path) orelse {
            r.trouble = true;
            return;
        };
        defer r.ctx.gpa.free(bytes);
        // A book has no page to draw here: it is printed as text.
        const is_book = document.book.looksLike(bytes);
        const columns: usize = if (r.stdout_tty) (if (size.query(Io.File.stdout())) |s| @min(s.cols, 80) else 80) else 0;
        const got = document.print.run(r.ctx.gpa, .{
            .bytes = bytes,
            .password = r.password,
            .range = r.range,
            .text = r.pictures == null or is_book,
            .books = true,
            .width = columns,
            .form_feed = !r.stdout_tty,
        }) catch {
            safe_text.warn(r.ctx, "{s}: out of memory", .{path});
            r.trouble = true;
            return;
        };
        defer got.deinit(r.ctx.gpa);
        if (!input.succeeded(r.ctx, path, got.status)) {
            r.trouble = true;
            return;
        }
        if (got.status.exited == document.print.page_failed) {
            safe_text.warn(r.ctx, "{s}: some pages could not be read", .{path});
            r.trouble = true;
        }
        if (r.range.first > got.pages) {
            safe_text.warn(r.ctx, "{s}: no {s} {d} (it has {d})", .{ path, if (is_book) "chapter" else "page", r.range.first, got.pages });
            r.trouble = true;
            return;
        }
        if (!is_book) if (r.pictures) |*pictures| {
            var n = r.range.first - 1;
            while (n < @min(r.range.last, got.pages)) : (n += 1) try r.picture(pictures, path, bytes, n);
            return;
        };
        if (got.text.len == 0) return;
        if (r.printed and r.stdout_tty) r.w.writeByte('\n') catch return error.Output;
        r.w.writeAll(got.text) catch return error.Output;
        r.w.flush() catch return error.Output;
        r.printed = true;
    }

    fn picture(r: *Run, s: *Pictures, path: []const u8, bytes: []const u8, index: usize) error{Output}!void {
        const gpa = r.ctx.gpa;
        const page = (raster.page(gpa, bytes, r.password, index, s.bounds()) catch null) orelse {
            safe_text.warn(r.ctx, "{s}: page {d} could not be drawn", .{ path, index + 1 });
            r.trouble = true;
            return;
        };
        defer page.deinit(gpa);
        var options, const newlines = s.options(page.width, page.height);
        const id = s.id + (s.shown % root.terminal.picture_id.span_per_run);
        s.shown +%= 1;
        if (s.watch) options.reply_id = id;
        options.gpa = gpa;
        var ready = transfer.Prepared.init(r.ctx.io, gpa, s.method, page.width, page.height, page.rgba);
        defer ready.deinit(r.ctx.io, gpa);
        renderer.render(r.w, s.backend, ready.image(), options) catch |e| switch (e) {
            error.OutOfMemory => {
                safe_text.warn(r.ctx, "{s}: page {d}: out of memory", .{ path, index + 1 });
                r.trouble = true;
                return;
            },
            else => return error.Output,
        };
        r.w.flush() catch return error.Output;
        if (s.watch) {
            // A shared memory object must stay until the terminal has read it.
            const wait = if (ready.method == .shared_memory) @max(r.timeout_ms, 5000) else r.timeout_ms;
            var buf: [256]u8 = undefined;
            if (transfer.refusal(r.ctx.io, id, wait, &buf)) |why| {
                safe_text.warn(r.ctx, "{s}: the terminal refused page {d}{s}{s}", .{ path, index + 1, if (why.len > 0) ": " else "", why });
                r.trouble = true;
                root.protocol.kitty_graphics.writeDeleteImage(r.w, id, true, .none) catch return error.Output;
                r.w.flush() catch return error.Output;
                return;
            }
        }
        for (0..newlines) |_| r.w.writeByte('\n') catch return error.Output;
        r.w.flush() catch return error.Output;
    }
};

pub fn main(ctx: cli.Context) u8 {
    var range: document.search.Range = .{};
    var text_only = false;
    var fit_width = false;
    var width: ?u32 = null;
    var requested: ?renderer.Backend = null;
    var medium: transfer.Request = .auto;
    var timeout_ms: i32 = 500;
    var password: input.Password = .{};

    var json_in = false;
    var p = getopt.Parser.init(ctx, "hp:tfw:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "pages", .arg = .required, .id = 'p' },
        .{ .name = "text", .id = 't' },
        .{ .name = "fit-width", .id = 'f' },
        .{ .name = "width", .arg = .required, .id = 'w' },
        .{ .name = "protocol", .arg = .required, .id = 1100 },
        .{ .name = "medium", .arg = .required, .id = 1101 },
        .{ .name = "timeout", .arg = .required, .id = 1102 },
        .{ .name = "password", .arg = .required, .id = 1103 },
        .{ .name = "password-file", .arg = .required, .id = 1104 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "pcat (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'p' => range = document.search.Range.parse(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid page range: '{s}'", .{o.arg.?});
                return 2;
            },
            't' => text_only = true,
            'f' => fit_width = true,
            'w' => {
                const n = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                if (n == 0 or n > 10000) {
                    getopt.usageError(ctx, "invalid width: '{s}'", .{o.arg.?});
                    return 2;
                }
                width = n;
            },
            1100 => {
                requested = if (std.mem.eql(u8, o.arg.?, "auto")) null else renderer.Backend.parse(o.arg.?) orelse {
                    getopt.usageError(ctx, "invalid protocol: '{s}' (use auto, kitty, sixel, iterm2 or ansi)", .{o.arg.?});
                    return 2;
                };
            },
            1101 => medium = transfer.Request.parse(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid medium: '{s}' (use auto, inline, zlib or shm)", .{o.arg.?});
                return 2;
            },
            1102 => {
                timeout_ms = std.fmt.parseInt(i32, o.arg.?, 10) catch 0;
                if (timeout_ms < 1 or timeout_ms > 60000) {
                    getopt.usageError(ctx, "invalid timeout: '{s}'", .{o.arg.?});
                    return 2;
                }
            },
            1103 => password.text = o.arg.?,
            1104 => if (!password.fromFile(ctx, o.arg.?)) return 2,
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
    if (text_only and (requested != null or fit_width or width != null)) {
        getopt.usageError(ctx, "--text cannot be combined with --protocol, --fit-width or --width", .{});
        return 2;
    }
    if (fit_width and width != null) {
        getopt.usageError(ctx, "--fit-width and --width exclude each other", .{});
        return 2;
    }

    const stdout_tty = Io.File.stdout().isTty(ctx.io) catch false;
    var pictures: ?Pictures = null;
    var fonts: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer fonts.deinit();
    if (!text_only and (stdout_tty or requested != null)) {
        const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
        const detected = root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms }) catch |e| switch (e) {
            error.Interrupted => return 130,
            error.NoTerminal, error.Unsupported => root.terminal.capabilities.Capabilities{ .hints = hints },
            error.ReadFailed, error.WriteFailed => {
                safe_text.warn(ctx, "terminal I/O failed while detecting capabilities", .{});
                return 4;
            },
        };
        const backend = switch (renderer.select(&detected, requested)) {
            .backend => |b| b,
            .unavailable => |proto| {
                if (require.require(ctx, &detected, proto, .{ .allow_unknown = true })) |code| return code;
                unreachable;
            },
        };
        // Unasked, text reads better than a page made of characters.
        const usable = requested != null or backend != .ansi;
        if (usable) {
            const mode = if (backend == .kitty) root.terminal.detect.passthroughFor(detected.hints) else .none;
            const watch = backend == .kitty and stdout_tty and detected.answered and mode == .none and detected.hints.multiplexer == .none;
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
            var sent_as = method;
            if (medium == .auto and watch) {
                if (root.terminal.session.Session.open(ctx.io)) |opened| {
                    var session = opened;
                    defer session.close();
                    sent_as = transfer.orCompressed(&session, ctx.gpa, method, timeout_ms) catch method;
                } else |_| {}
            }
            pictures = .{
                .backend = backend,
                .colors = renderer.colorsFor(detected.hints),
                .passthrough = mode,
                .method = sent_as,
                .watch = watch,
                .term = size.query(Io.File.stdout()) orelse .{ .cols = 80, .rows = 24, .cell_width = size.default_cell_width, .cell_height = size.default_cell_height, .cell_known = false },
                .width = width,
                .fit_width = fit_width,
                .id = root.terminal.picture_id.forThisRun(ctx.io),
            };
            raster.loadFonts(ctx.io, fonts.allocator());
        }
    }

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    var run: Run = .{
        .ctx = ctx,
        .w = &out.interface,
        .password = password.get(),
        .range = range,
        .stdout_tty = stdout_tty,
        .timeout_ms = timeout_ms,
        .pictures = pictures,
    };
    for (files) |path| run.file(path) catch return 4;
    return if (run.trouble) 1 else 0;
}

test "help names every option" {
    inline for (.{ "--pages", "--text", "--fit-width", "--width", "--protocol", "--medium", "--timeout", "--password-file" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

test "one side of a page is given to the terminal" {
    const t = std.testing;
    var s: Pictures = .{ .passthrough = .none, .method = .inline_data, .watch = false, .term = .{ .cols = 80, .rows = 25, .cell_width = 10, .cell_height = 20, .cell_known = true }, .width = null, .fit_width = false, .id = 1 };
    // A tall page is limited by the rows, a wide one by the columns.
    try t.expectEqual(@as(?u32, 24), s.options(340, 480)[0].rows);
    try t.expectEqual(@as(?u32, null), s.options(340, 480)[0].columns);
    try t.expectEqual(@as(?u32, 80), s.options(800, 300)[0].columns);
    s.fit_width = true;
    try t.expectEqual(@as(u32, 0), s.bounds().height);
    try t.expectEqual(@as(?u32, 80), s.options(800, 1130)[0].columns);
    s.passthrough = .tmux;
    const o, const newlines = s.options(800, 1130);
    try t.expectEqual(o.rows.?, newlines);
    try t.expect(o.keep_cursor);
}
