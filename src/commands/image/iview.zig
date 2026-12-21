// SPDX-License-Identifier: GPL-2.0-or-later
//! iview: browse a collection of images in the terminal. A list on the left,
//! the selected image's details and a preview on the right (Kitty graphics).
//! Enter shows the image as large as the terminal allows. Decoding happens in
//! the child process of the image decoder, only for the image you stop on.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const image = root.media.image;
const actions = root.files.actions;
const browse = root.media.video.browse;
const renderer = root.protocol.renderer;
const size_mod = root.terminal.size;
const Session = root.terminal.session.Session;

const help_text =
    \\Usage: iview [OPTION]... [FILE|DIRECTORY]...
    \\Browse images: a list, the selected image's details and a preview (Kitty,
    \\iTerm2 or Sixel graphics, else characters). Enter shows the image as large
    \\as the terminal allows. With no operand, names are read from standard
    \\input, one per line, when it is not a terminal; otherwise the current
    \\directory is used.
    \\
    \\  -r, --recursive     descend into directories
    \\  -0, --null          names on standard input end with NUL, not newline
    \\  -t, --timeout=MS    wait at most MS milliseconds for the terminal
    \\                        (1-60000, default 500)
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Keys: j/k or arrows move, PgUp/PgDn page, g/G first/last, / filter by
    \\words in the name (Enter keeps it, Esc clears it), Enter shows the image
    \\large, q or Esc quits. In the large view: space, n or the right arrow for
    \\the next image, backspace, p or the left arrow for the previous, q or Esc
    \\to go back.
    \\
    \\In either: y copies the file's full path, P quits and prints it, F2
    \\renames, F8 or Delete moves it to the trash.
    \\
    \\Exit status: 0 quit normally; 1 nothing to browse; 2 usage error; 4
    \\terminal I/O error.
    \\
    \\Examples:
    \\  iview ~/Pictures
    \\  iview -r ~/Pictures/holiday
    \\  igrep -r --min-width=3000 ~/Pictures | iview
    \\
    \\See iview(1) in the manual (man iview).
    \\
;

const image_extensions = [_][]const u8{
    "png", "jpg", "jpeg", "gif", "bmp", "webp", "qoi", "tif", "tiff", "tga", "pcx", "svg", "pnm", "pbm", "pgm", "ppm", "pam",
};

fn isFile(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

fn isImageName(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    for (image_extensions) |e| {
        if (std.ascii.eqlIgnoreCase(name[dot + 1 ..], e)) return true;
    }
    return false;
}

/// Pictures kept in memory are at most this many pixels on a side.
const keep_side = 1600;
const max_cached = 12;

const Entry = struct {
    path: []const u8,
    /// Moved to the trash while we ran.
    gone: bool = false,
    /// Owns everything below.
    arena: ?std.heap.ArenaAllocator = null,
    tried: bool = false,
    ok: bool = false,
    info: ?image.info.Info = null,
    file_size: u64 = 0,
    camera: ?[]const u8 = null,
    taken: ?[]const u8 = null,
    why: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    rgba: []const u8 = &.{},
};

const App = struct {
    display: renderer.Display = .{},
    ctx: cli.Context,
    session: *Session,
    entries: []Entry,
    files: *actions.Actions,
    visible: std.ArrayList(usize) = .empty,
    sel: usize = 0,
    top: usize = 0,
    query: [128]u8 = undefined,
    query_len: usize = 0,
    typing: bool = false,
    /// Leave the program, from the large view.
    leaving: bool = false,
    cached: usize = 0,
    term: size_mod.Size = undefined,

    fn queryText(a: *const App) []const u8 {
        return a.query[0..a.query_len];
    }

    fn refilter(a: *App) void {
        a.visible.clearRetainingCapacity();
        for (a.entries, 0..) |e, i| {
            if (!e.gone and browse.matches(e.path, a.queryText())) a.visible.append(a.ctx.gpa, i) catch break;
        }
        a.sel = 0;
        a.top = 0;
    }

    /// Do what a key that acts on the file asked for. True to leave.
    fn apply(a: *App, result: actions.Result) bool {
        switch (result) {
            .none => {},
            .quit => return true,
            .send => |bytes| a.session.write(bytes) catch {},
            .renamed => |path| if (a.current()) |e| {
                e.path = path;
            },
            .trashed => if (a.current()) |e| {
                const at = a.sel;
                e.gone = true;
                a.refilter();
                a.sel = @min(at, a.visible.items.len -| 1);
            },
        }
        return false;
    }

    fn current(a: *App) ?*Entry {
        if (a.visible.items.len == 0) return null;
        return &a.entries[a.visible.items[a.sel]];
    }

    fn readSize(a: *App) void {
        a.term = size_mod.query(a.session.file) orelse .{
            .cols = 80,
            .rows = 24,
            .cell_width = size_mod.default_cell_width,
            .cell_height = size_mod.default_cell_height,
            .cell_known = false,
        };
    }

    /// Read, describe and decode the image, once.
    fn load(a: *App, e: *Entry) void {
        if (e.tried) return;
        e.tried = true;
        if (e.arena == null) e.arena = std.heap.ArenaAllocator.init(a.ctx.gpa);
        const arena = e.arena.?.allocator();
        const data = Io.Dir.cwd().readFileAlloc(a.ctx.io, e.path, a.ctx.gpa, .limited(image.load.max_file_bytes)) catch |err| {
            e.why = if (err == error.StreamTooLong) "larger than 64 MiB" else "cannot be read";
            return;
        };
        defer a.ctx.gpa.free(data);
        e.file_size = data.len;
        e.info = image.info.read(data[0..@min(data.len, 256 * 1024)]);
        if (e.info) |i| if (image.exif.read(data, i.format)) |x| {
            if (x.date_taken) |d| e.taken = arena.dupe(u8, d) catch null;
            if (x.model) |m| {
                e.camera = if (x.make) |mk|
                    std.fmt.allocPrint(arena, "{s} {s}", .{ mk, m }) catch null
                else
                    arena.dupe(u8, m) catch null;
            }
        };
        const loaded = image.load.fromBytes(a.ctx.gpa, data) catch |err| {
            e.why = image.load.describe(err);
            return;
        };
        defer loaded.pixels.deinit(a.ctx.gpa);
        const sw: u32 = @intCast(loaded.pixels.width);
        const sh: u32 = @intCast(loaded.pixels.height);
        const fit = image.scale.fit(sw, sh, keep_side, keep_side);
        const px = if (fit.width < sw)
            image.scale.shrink(arena, loaded.pixels.rgba, sw, sh, fit.width, fit.height) catch {
                e.why = "out of memory";
                return;
            }
        else
            arena.dupe(u8, loaded.pixels.rgba) catch {
                e.why = "out of memory";
                return;
            };
        e.rgba = px;
        e.width = fit.width;
        e.height = fit.height;
        e.ok = true;
        a.cached += 1;
        if (a.cached > max_cached) a.evictOthers(e);
    }

    fn evictOthers(a: *App, keep: *Entry) void {
        for (a.entries) |*e| {
            if (e == keep) continue;
            if (e.arena) |*ar| {
                ar.deinit();
                e.* = .{ .path = e.path, .gone = e.gone };
            }
        }
        a.cached = 1;
    }

    // ---- drawing ----

    fn listWidth(a: *const App) u32 {
        return std.math.clamp(a.term.cols / 3, 20, 48);
    }

    fn drawList(a: *App, w: *Io.Writer) !void {
        const lw = a.listWidth();
        const height: usize = a.term.rows -| 1;
        a.top = browse.scrollTop(a.top, a.sel, height, a.visible.items.len);
        var row: usize = 0;
        while (row < height) : (row += 1) {
            try w.print("\x1b[{d};1H", .{row + 1});
            const idx = a.top + row;
            if (idx < a.visible.items.len) {
                const e = a.entries[a.visible.items[idx]];
                var nb: [256]u8 = undefined;
                const shown = browse.fitName(nb[0..@min(nb.len, lw - 1)], e.path);
                const selected = idx == a.sel;
                if (selected) try w.writeAll("\x1b[7m");
                try w.writeAll(shown);
                var pad = lw - shown.len;
                while (pad > 0) : (pad -= 1) try w.writeByte(' ');
                if (selected) try w.writeAll("\x1b[0m");
            } else {
                var pad = lw;
                while (pad > 0) : (pad -= 1) try w.writeByte(' ');
            }
            try w.writeAll("\x1b[2m|\x1b[0m");
        }
    }

    fn drawStatus(a: *App, w: *Io.Writer, left: []const u8) !void {
        try w.print("\x1b[{d};1H\x1b[7m", .{a.term.rows});
        try w.splatByteAll(' ', a.term.cols);
        try w.print("\x1b[{d};1H", .{a.term.rows});
        const count = a.visible.items.len;
        var rb: [48]u8 = undefined;
        const right = std.fmt.bufPrint(&rb, "{d}/{d} ", .{ if (count == 0) 0 else a.sel + 1, count }) catch "";
        // What is said must end before the counter, or the counter hides its end.
        const room = @max(1, a.term.cols -| right.len -| 2);
        var nb: [256]u8 = undefined;
        if (a.typing) {
            try w.print(" filter: {s}_", .{browse.fitName(nb[0..@min(nb.len, room)], a.queryText())});
        } else {
            try w.print(" {s}", .{browse.fitName(nb[0..@min(nb.len, room)], a.files.status() orelse left)});
        }
        if (a.term.cols > right.len) try w.print("\x1b[{d};{d}H{s}", .{ a.term.rows, a.term.cols - right.len + 1, right });
        try w.writeAll("\x1b[0m");
    }

    fn text(a: *App, w: *Io.Writer, row: u32, x: u32, pane_w: usize, label: []const u8, value: []const u8) !u32 {
        if (row >= a.term.rows) return row;
        var nb: [256]u8 = undefined;
        const room = if (pane_w > 9) @min(nb.len, pane_w - 9) else 1;
        try w.print("\x1b[{d};{d}H\x1b[K\x1b[2m{s: <8}\x1b[0m {s}", .{ row, x, label, if (label.len == 0) browse.fitText(nb[0..room], value) else browse.fitName(nb[0..room], value) });
        return row + 1;
    }

    fn drawPane(a: *App, w: *Io.Writer) !void {
        const x = a.listWidth() + 3;
        if (x + 10 > a.term.cols) return;
        const pane_w: usize = a.term.cols - x + 1;
        var row: u32 = 1;
        const e = a.current() orelse {
            try w.print("\x1b[{d};{d}H\x1b[K(nothing to show)", .{ row, x });
            return;
        };
        var nb: [256]u8 = undefined;
        try w.print("\x1b[{d};{d}H\x1b[K\x1b[1m{s}\x1b[0m", .{ row, x, browse.fitName(nb[0..@min(nb.len, pane_w)], std.fs.path.basename(e.path)) });
        row += 2;
        var buf: [200]u8 = undefined;
        if (e.info) |i| {
            row = try a.text(w, row, x, pane_w, "Format", i.format.name());
            row = try a.text(w, row, x, pane_w, "Size", std.fmt.bufPrint(&buf, "{d} x {d} ({d:.1} MP)", .{ i.width, i.height, @as(f64, @floatFromInt(i.pixels())) / 1e6 }) catch "");
            row = try a.text(w, row, x, pane_w, "File", humanSize(&buf, e.file_size));
            if (i.color) |c| row = try a.text(w, row, x, pane_w, "Colour", c);
            if (i.alpha) |al| if (al) {
                row = try a.text(w, row, x, pane_w, "Alpha", "yes");
            };
            if (i.frames) |f| if (f > 1) {
                row = try a.text(w, row, x, pane_w, "Frames", std.fmt.bufPrint(&buf, "{d}", .{f}) catch "");
            };
            if (i.icc()) |p| row = try a.text(w, row, x, pane_w, "Profile", p);
        }
        if (e.camera) |c| row = try a.text(w, row, x, pane_w, "Camera", c);
        if (e.taken) |t| row = try a.text(w, row, x, pane_w, "Taken", t);
        if (e.tried and !e.ok) row = try a.text(w, row, x, pane_w, "Problem", e.why);
        row += 1;
        var r = row;
        while (r < a.term.rows) : (r += 1) try w.print("\x1b[{d};{d}H\x1b[K", .{ r, x });
        if (e.ok) try a.drawPicture(w, e, x, row, @intCast(pane_w), a.term.rows -| row -| 1, 2);
    }

    /// The picture in a box of `max_cols` x `max_rows` cells at (`row`, `x`).
    fn drawPicture(a: *App, w: *Io.Writer, e: *Entry, x: u32, row: u32, max_cols: u32, max_rows: u32, max_scale: u32) !void {
        if (max_rows < 2 or max_cols < 2) return;
        const cells = browse.previewCellsUpTo(e.width, e.height, a.term.cell_width, a.term.cell_height, max_cols, max_rows, max_scale);
        // Send no more pixels than the picture will cover on screen.
        var pw = e.width;
        var ph = e.height;
        var data: []const u8 = e.rgba;
        var small: ?[]u8 = null;
        defer if (small) |b| a.ctx.gpa.free(b);
        if (a.term.cell_known and a.display.backend == .kitty) {
            const box_w = cells.cols * a.term.cell_width;
            const box_h = cells.rows * a.term.cell_height;
            const fit = image.scale.fit(pw, ph, box_w, box_h);
            if (fit.width < pw and fit.width > 0 and fit.height > 0) {
                if (image.scale.shrink(a.ctx.gpa, e.rgba, pw, ph, fit.width, fit.height)) |b| {
                    small = b;
                    data = b;
                    pw = fit.width;
                    ph = fit.height;
                } else |_| {}
            }
        }
        const side = size_mod.oneSide(e.width, e.height, .{ .cols = cells.cols, .rows = cells.rows }, a.term.cell_width, a.term.cell_height, a.term.cell_known);
        try w.print("\x1b[{d};{d}H", .{ row, x });
        renderer.render(w, a.display.backend, .{ .rgba = .{ .width = pw, .height = ph, .data = data } }, .{
            .columns = side.columns,
            .rows = side.rows,
            .keep_cursor = true,
            .gpa = a.ctx.gpa,
            .cell_width = a.term.cell_width,
            .cell_height = a.term.cell_height,
            .colors = a.display.colors,
            .column = x - 1,
        }) catch {};
    }

    fn redraw(a: *App, full: bool) void {
        var w: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer w.deinit();
        renderer.clear(&w.writer, a.display.backend, .none) catch {};
        if (full) w.writer.writeAll("\x1b[2J") catch {};
        a.drawList(&w.writer) catch return;
        a.drawStatus(&w.writer, "Enter view  / filter  y copy path  F2 rename  F8 trash  q quit") catch return;
        a.drawPane(&w.writer) catch return;
        a.session.write(w.written()) catch {};
    }

    /// The large view of the current image; returns false when the user quit
    /// the program from it (I/O error or Ctrl-C).
    fn large(a: *App) bool {
        var inbuf: [64]u8 = undefined;
        while (true) {
            const e = a.current() orelse return true;
            a.load(e);
            var w: Io.Writer.Allocating = .init(a.ctx.gpa);
            defer w.deinit();
            renderer.clear(&w.writer, a.display.backend, .none) catch {};
            w.writer.writeAll("\x1b[2J") catch {};
            // The large view is as large as the terminal allows.
            if (e.ok) a.drawPicture(&w.writer, e, 1, 1, a.term.cols, a.term.rows -| 2, 1000) catch {};
            var title: [300]u8 = undefined;
            const dims = if (e.info) |i| std.fmt.bufPrint(&title, "{s}  {d} x {d}", .{ std.fs.path.basename(e.path), i.width, i.height }) catch "" else e.why;
            a.drawStatus(&w.writer, dims) catch {};
            a.session.write(w.written()) catch return false;
            const n = a.session.read(&inbuf, 400) catch |err| return err != error.Interrupted and false;
            if (n == 0) {
                const before = a.term;
                a.readSize();
                if (before.cols != a.term.cols or before.rows != a.term.rows) continue;
                // Nothing happened: wait on.
                while (true) {
                    const m = a.session.read(&inbuf, 400) catch return false;
                    if (m == 0) {
                        const b2 = a.term;
                        a.readSize();
                        if (b2.cols != a.term.cols or b2.rows != a.term.rows) break;
                        continue;
                    }
                    if (a.largeKey(inbuf[0..m])) |done| {
                        if (done) return true;
                        break;
                    }
                }
                continue;
            }
            if (a.largeKey(inbuf[0..n])) |done| {
                if (done) return true;
            }
        }
    }

    /// Handle keys in the large view: null if none mattered, true to go back,
    /// false after moving to another image.
    fn largeKey(a: *App, bytes: []const u8) ?bool {
        var rest = bytes;
        var moved = false;
        var count = a.visible.items.len;
        while (browse.nextKey(rest)) |k| {
            rest = rest[k.len..];
            if (a.files.browserKey(k.key, if (a.current()) |e| e.path else null)) |result| {
                if (a.apply(result)) {
                    a.leaving = true;
                    return true;
                }
                count = a.visible.items.len;
                moved = true;
                continue;
            }
            switch (k.key) {
                .escape => return true,
                .right, .down => {
                    a.sel = browse.move(a.sel, 1, count);
                    moved = true;
                },
                .left, .up, .backspace => {
                    a.sel = browse.move(a.sel, -1, count);
                    moved = true;
                },
                .byte => |b| switch (b) {
                    'q', 'Q' => return true,
                    ' ', 'n', 'j' => {
                        a.sel = browse.move(a.sel, 1, count);
                        moved = true;
                    },
                    'p', 'k' => {
                        a.sel = browse.move(a.sel, -1, count);
                        moved = true;
                    },
                    else => {},
                },
                else => {},
            }
        }
        return if (moved) false else null;
    }
};

fn humanSize(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1 << 30)
        std.fmt.bufPrint(buf, "{d:.1} GiB", .{f / (1 << 30)})
    else if (n >= 1 << 20)
        std.fmt.bufPrint(buf, "{d:.1} MiB", .{f / (1 << 20)})
    else if (n >= 1 << 10)
        std.fmt.bufPrint(buf, "{d:.1} KiB", .{f / (1 << 10)})
    else
        std.fmt.bufPrint(buf, "{d} bytes", .{n})) catch "";
}

pub fn main(ctx: cli.Context) u8 {
    var recursive = false;
    var nul = false;
    var timeout_ms: i32 = 500;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hr0t:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "null", .id = '0' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "iview (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'r' => recursive = true,
            '0' => nul = true,
            't' => {
                timeout_ms = std.fmt.parseInt(i32, o.arg.?, 10) catch 0;
                if (timeout_ms < 1 or timeout_ms > 60000) {
                    getopt.usageError(ctx, "invalid value: '{s}'", .{o.arg.?});
                    return 2;
                }
            },
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const operands = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .viewer = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };

    var names = std.heap.ArenaAllocator.init(ctx.gpa);
    defer names.deinit();
    var list: std.ArrayList(Entry) = .empty;
    defer list.deinit(ctx.gpa);
    const stdin_is_tty = Io.File.stdin().isTty(ctx.io) catch true;
    // The name to start on.
    var chosen: ?[]const u8 = null;
    if (operands.len == 0 and !stdin_is_tty) {
        var rbuf: [4096]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(ctx.io, &rbuf);
        const bytes = stdin.interface.allocRemaining(ctx.gpa, .limited(256 * 1024 * 1024)) catch {
            safe_text.warn(ctx, "standard input: cannot be read (or is larger than 256 MiB)", .{});
            return 4;
        };
        defer ctx.gpa.free(bytes);
        var parts = std.mem.splitScalar(u8, bytes, if (nul) 0 else '\n');
        while (parts.next()) |name| {
            if (name.len == 0) continue;
            const copy = names.allocator().dupe(u8, name) catch return 4;
            list.append(ctx.gpa, .{ .path = copy }) catch return 4;
        }
    } else if (operands.len == 0) {
        addOperand(ctx, &names, &list, ".", recursive);
    } else if (operands.len == 1 and isFile(ctx.io, operands[0])) {
        // One picture: the others in its folder come with it.
        const name = std.fs.path.basename(operands[0]);
        addOperand(ctx, &names, &list, std.fs.path.dirname(operands[0]) orelse ".", false);
        for (list.items) |e| {
            if (std.mem.eql(u8, std.fs.path.basename(e.path), name)) {
                chosen = name;
                break;
            }
        } else {
            list.clearRetainingCapacity();
            addOperand(ctx, &names, &list, operands[0], false);
        }
    } else for (operands) |path| addOperand(ctx, &names, &list, path, recursive);
    if (list.items.len == 0) {
        safe_text.warn(ctx, "no images to browse", .{});
        return 1;
    }
    std.mem.sort(Entry, list.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            return root.files.walk.naturalLess(x.path, y.path);
        }
    }.less);

    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    const detected = root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms }) catch |e| switch (e) {
        error.Interrupted => return 130,
        else => {
            safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
            return 4;
        },
    };

    var files: actions.Actions = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .arena = names.allocator(),
        .home = cli.getenv(ctx, "HOME") orelse "",
        .xdg_data_home = cli.getenv(ctx, "XDG_DATA_HOME"),
    };
    // After the terminal is given back: defers run last first.
    defer files.printPicked();
    var session = Session.open(ctx.io) catch {
        safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    defer session.close();
    var app: App = .{ .ctx = ctx, .session = &session, .entries = list.items, .files = &files, .display = renderer.Display.of(&detected) };
    defer app.visible.deinit(ctx.gpa);
    defer for (app.entries) |*e| {
        if (e.arena) |*ar| ar.deinit();
    };
    app.refilter();
    if (chosen) |name| for (app.visible.items, 0..) |index, i| {
        if (std.mem.eql(u8, std.fs.path.basename(app.entries[index].path), name)) app.sel = i;
    };
    app.readSize();

    session.write("\x1b[?1049h\x1b[?25l") catch return 4;
    defer session.write("\x1b[?25h\x1b[?1049l") catch {};
    app.redraw(true);

    var pending = true;
    var rc: u8 = 0;
    var inbuf: [256]u8 = undefined;
    loop: while (true) {
        const n = session.read(&inbuf, if (pending) 150 else 400) catch |e| {
            if (e != error.Interrupted) rc = 4;
            break :loop;
        };
        if (n == 0) {
            const before = app.term;
            app.readSize();
            if (before.cols != app.term.cols or before.rows != app.term.rows) {
                app.redraw(true);
                pending = true;
            } else if (pending) {
                if (app.current()) |e| app.load(e);
                app.redraw(false);
                pending = false;
            }
            continue;
        }
        var changed = false;
        var view = false;
        var rest: []const u8 = inbuf[0..n];
        while (browse.nextKey(rest)) |k| {
            rest = rest[k.len..];
            if (app.files.busy() or !app.typing) {
                if (app.files.browserKey(k.key, if (app.current()) |e| e.path else null)) |result| {
                    if (app.apply(result)) break :loop;
                    changed = true;
                    continue;
                }
            }
            if (app.typing) {
                switch (k.key) {
                    .enter => app.typing = false,
                    .escape => {
                        app.typing = false;
                        app.query_len = 0;
                        app.refilter();
                    },
                    .backspace => {
                        if (app.query_len > 0) app.query_len -= 1;
                        app.refilter();
                    },
                    .byte => |b| if (b >= 0x20 and b != 0x7f and app.query_len < app.query.len) {
                        app.query[app.query_len] = b;
                        app.query_len += 1;
                        app.refilter();
                    },
                    else => {},
                }
                changed = true;
                continue;
            }
            const count = app.visible.items.len;
            const page: isize = @intCast(@max(1, app.term.rows -| 2));
            const old = app.sel;
            switch (k.key) {
                .up => app.sel = browse.move(app.sel, -1, count),
                .down => app.sel = browse.move(app.sel, 1, count),
                .page_up => app.sel = browse.move(app.sel, -page, count),
                .page_down => app.sel = browse.move(app.sel, page, count),
                .home => app.sel = 0,
                .end => app.sel = if (count == 0) 0 else count - 1,
                .enter, .right => view = true,
                .escape => if (app.query_len > 0) {
                    app.query_len = 0;
                    app.refilter();
                    changed = true;
                } else break :loop,
                .byte => |b| switch (b) {
                    'q', 'Q' => break :loop,
                    'j' => app.sel = browse.move(app.sel, 1, count),
                    'k' => app.sel = browse.move(app.sel, -1, count),
                    'g' => app.sel = 0,
                    'G' => app.sel = if (count == 0) 0 else count - 1,
                    '/' => {
                        app.typing = true;
                        changed = true;
                    },
                    else => {},
                },
                else => {},
            }
            if (app.sel != old) changed = true;
        }
        if (view) {
            if (!app.large() or app.leaving) break :loop;
            app.readSize();
            app.redraw(true);
            pending = false;
        } else if (changed) {
            app.redraw(false);
            pending = true;
        }
    }
    return rc;
}

fn addOperand(ctx: cli.Context, names: *std.heap.ArenaAllocator, list: *std.ArrayList(Entry), path: []const u8, recursive: bool) void {
    var found: std.ArrayList([]const u8) = .empty;
    defer found.deinit(ctx.gpa);
    root.files.walk.collect(ctx.gpa, ctx.io, names.allocator(), &found, path, .{ .recursive = recursive, .matches = &isImageName }) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, @errorName(e) });
    };
    for (found.items) |file| list.append(ctx.gpa, .{ .path = file }) catch return;
}

test "help names every option" {
    inline for (.{ "--recursive", "--null", "--timeout" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

test "isImageName" {
    try std.testing.expect(isImageName("a/b.JPEG"));
    try std.testing.expect(isImageName("x.tiff"));
    try std.testing.expect(!isImageName("clip.mp4"));
    try std.testing.expect(!isImageName("png"));
}
