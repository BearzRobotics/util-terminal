// SPDX-License-Identifier: GPL-2.0-or-later
//! vview: browse a collection of videos in the terminal. A list on the left,
//! the selected video's details and a strip of frames from it on the right
//! (Kitty graphics). Enter plays it with the vplay player. Probing and frame
//! making are done by ffprobe and ffmpeg in child processes, only for the video
//! you stop on, and are kept for a while so going back is instant.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const probe = root.media.video.probe;
const frames = root.media.video.frames;
const play = root.media.video.play;
const actions = root.files.actions;
const browse = root.media.video.browse;
const format = root.media.image.format;
const renderer = root.protocol.renderer;
const size_mod = root.terminal.size;
const Session = root.terminal.session.Session;
const vplay = @import("vplay.zig");

const help_text =
    \\Usage: vview [OPTION]... [FILE|DIRECTORY]...
    \\       vview [OPTION]... --from-json
    \\Browse videos: a list, the selected video's details and a strip of frames
    \\from it (needs ffprobe and ffmpeg from FFmpeg). Enter plays
    \\the video. With no operand, names are read from standard input, one per
    \\line, when it is not a terminal; otherwise the current directory is used.
    \\
    \\  -r, --recursive     descend into directories
    \\  -0, --null          names on standard input end with NUL, not newline
    \\      --from-json     read the JSON array that vinfo or vgrep --json
    \\                        writes from standard input (nothing is probed)
    \\  -w, --width=PX      widest frame sent when playing (default 960)
    \\  -t, --timeout=MS    wait at most MS milliseconds for the terminal
    \\                        (1-60000, default 500)
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Keys: j/k or arrows move, PgUp/PgDn page, g/G first/last, / filter by
    \\words in the name (Enter keeps it, Esc clears it), Enter or p play,
    \\q or Esc quit. While playing: q or Esc stop, space pauses.
    \\y copies the file's full path, P quits and prints it, F2 renames, F8 or
    \\Delete moves it to the trash.
    \\
    \\Exit status: 0 quit normally; 1 nothing to browse; 2 usage error; 3 ffmpeg
    \\or ffprobe is missing; 4 terminal I/O error.
    \\
    \\Examples:
    \\  vview ~/Videos
    \\  vview -r ~/Videos/holiday
    \\  vgrep -r --min-duration=600 --codec=h264 ~/Videos | vview
    \\
    \\See vview(1) in the manual (man vview).
    \\
;

const video_extensions = [_][]const u8{
    "mp4", "m4v", "mkv", "webm", "avi", "mov", "mpg", "mpeg", "ts", "m2ts", "flv", "wmv", "ogv", "3gp",
};

fn isVideoName(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    for (video_extensions) |e| {
        if (std.ascii.eqlIgnoreCase(name[dot + 1 ..], e)) return true;
    }
    return false;
}

/// Image id of the preview.
const max_cached = 40;

const Entry = struct {
    path: []const u8,
    /// Moved to the trash while we ran.
    gone: bool = false,
    /// Owns `probe` and `png` when they were made here (not from JSON).
    arena: ?std.heap.ArenaAllocator = null,
    probe: ?probe.Probe = null,
    probe_tried: bool = false,
    /// `probe` came from standard input (not from ffprobe) and is kept.
    probe_from_json: bool = false,
    png: ?[]const u8 = null,
    thumb_tried: bool = false,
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
    message: [160]u8 = undefined,
    message_len: usize = 0,
    cached: usize = 0,
    max_width: u32,
    timeout_ms: i32,
    term: size_mod.Size = undefined,

    fn queryText(a: *const App) []const u8 {
        return a.query[0..a.query_len];
    }

    fn setMessage(a: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&a.message, fmt, args) catch a.message[0..0];
        a.message_len = s.len;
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

    /// Probe the entry and make its frame strip, once.
    fn load(a: *App, e: *Entry) void {
        if (e.arena == null) e.arena = std.heap.ArenaAllocator.init(a.ctx.gpa);
        const arena = e.arena.?.allocator();
        if (!e.probe_tried) {
            e.probe_tried = true;
            e.probe = probe.run(arena, a.ctx.io, e.path) catch null;
        }
        if (!e.thumb_tried) {
            e.thumb_tried = true;
            const p = e.probe orelse return;
            if (probe_firstVideo(p) == null) return;
            var o: frames.Options = .{ .width = 200 };
            if ((root.media.video.filter.videoDuration(p) orelse 0) > 0) {
                o.tiles = .{ .cols = 3, .rows = 2 };
                o.duration = root.media.video.filter.videoDuration(p).?;
            } else o.width = 400;
            e.png = frames.make(arena, a.ctx.io, e.path, o) catch null;
            a.cached += 1;
            if (a.cached > max_cached) a.evictOthers(e);
        }
    }

    fn evictOthers(a: *App, keep: *Entry) void {
        for (a.entries) |*e| {
            if (e == keep) continue;
            if (e.arena) |*ar| {
                ar.deinit();
                e.arena = null;
                if (!e.probe_from_json) {
                    e.probe = null;
                    e.probe_tried = false;
                }
                e.png = null;
                e.thumb_tried = false;
            }
        }
        a.cached = 1;
    }

    // ---- drawing ----

    fn listWidth(a: *const App) u32 {
        return std.math.clamp(a.term.cols / 3, 20, 48);
    }

    fn drawFrame(a: *App, w: *Io.Writer, full: bool) !void {
        if (full) try w.writeAll("\x1b[2J");
        try a.drawList(w);
        try a.drawStatus(w);
        try a.drawPane(w);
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

    fn drawStatus(a: *App, w: *Io.Writer) !void {
        try w.print("\x1b[{d};1H\x1b[7m", .{a.term.rows});
        try w.splatByteAll(' ', a.term.cols);
        try w.print("\x1b[{d};1H", .{a.term.rows});
        const count = a.visible.items.len;
        var rb: [48]u8 = undefined;
        const right = std.fmt.bufPrint(&rb, "{d}/{d} ", .{ if (count == 0) 0 else a.sel + 1, count }) catch "";
        // What is said must end before the counter, or the counter hides its end.
        const room = @max(1, a.term.cols -| right.len -| 2);
        if (a.typing) {
            var nb: [256]u8 = undefined;
            try w.print(" filter: {s}_", .{browse.fitName(nb[0..@min(nb.len, room)], a.queryText())});
        } else if (a.files.status()) |said| {
            var nb: [256]u8 = undefined;
            try w.print(" {s}", .{browse.fitName(nb[0..@min(nb.len, room)], said)});
        } else if (a.message_len > 0) {
            var nb: [256]u8 = undefined;
            try w.print(" {s}", .{browse.fitName(nb[0..@min(nb.len, room)], a.message[0..a.message_len])});
        } else {
            var nb: [256]u8 = undefined;
            try w.print("{s}", .{browse.fitText(nb[0..@min(nb.len, room + 1)], " Enter play  / filter  y copy path  F2 rename  F8 trash  q quit")});
        }
        if (a.term.cols > right.len) try w.print("\x1b[{d};{d}H{s}", .{ a.term.rows, a.term.cols - right.len + 1, right });
        try w.writeAll("\x1b[0m");
    }

    /// Details of the selected video; returns nothing, draws the preview too
    /// when it is already made.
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
        if (e.probe) |p| {
            row = try a.line(w, row, x, pane_w, "Length", p.duration, null);
            var buf: [200]u8 = undefined;
            if (p.size) |sz| row = try a.text(w, row, x, pane_w, "Size", humanSize(&buf, sz));
            row = try a.text(w, row, x, pane_w, "Format", p.format);
            for (p.streams) |s| {
                const s_text = switch (s.kind) {
                    .video => std.fmt.bufPrint(&buf, "{s} {d}x{d}{s}", .{ s.codec orelse "?", s.width orelse 0, s.height orelse 0, fpsText(&nb, s.fps) }) catch "",
                    .audio => std.fmt.bufPrint(&buf, "{s} {d} Hz {d} ch", .{ s.codec orelse "?", s.sample_rate orelse 0, s.channels orelse 0 }) catch "",
                    else => continue,
                };
                row = try a.text(w, row, x, pane_w, if (s.kind == .video) "Video" else "Audio", s_text);
            }
            for (p.tags) |t| {
                if (std.ascii.eqlIgnoreCase(t.key, "title")) {
                    row = try a.text(w, row, x, pane_w, "Title", t.value);
                    break;
                }
            }
        } else if (e.probe_tried) {
            row = try a.text(w, row, x, pane_w, "", "not readable as a media file");
        }
        row += 1;
        // Clear what the previous selection left below.
        var r = row;
        while (r < a.term.rows) : (r += 1) try w.print("\x1b[{d};{d}H\x1b[K", .{ r, x });
        if (e.png) |png| try a.drawThumb(w, png, x, row, pane_w);
    }

    fn line(a: *App, w: *Io.Writer, row: u32, x: u32, pane_w: usize, label: []const u8, secs: ?f64, _: ?u8) !u32 {
        var buf: [32]u8 = undefined;
        const s = secs orelse return row;
        const total: u64 = @intFromFloat(std.math.clamp(s, 0, 1e15));
        const clock = if (total >= 3600)
            std.fmt.bufPrint(&buf, "{d}:{d:0>2}:{d:0>2}", .{ total / 3600, total / 60 % 60, total % 60 }) catch ""
        else
            std.fmt.bufPrint(&buf, "{d}:{d:0>2}", .{ total / 60, total % 60 }) catch "";
        return a.text(w, row, x, pane_w, label, clock);
    }

    fn text(a: *App, w: *Io.Writer, row: u32, x: u32, pane_w: usize, label: []const u8, value: []const u8) !u32 {
        if (row >= a.term.rows) return row;
        var nb: [256]u8 = undefined;
        const room = if (pane_w > 9) @min(nb.len, pane_w - 9) else 1;
        try w.print("\x1b[{d};{d}H\x1b[K\x1b[2m{s: <8}\x1b[0m {s}", .{ row, x, label, if (label.len == 0) browse.fitText(nb[0..room], value) else browse.fitName(nb[0..room], value) });
        return row + 1;
    }

    fn drawThumb(a: *App, w: *Io.Writer, png: []const u8, x: u32, row: u32, pane_w: usize) !void {
        const sz = format.pngSize(png) catch return;
        const free_rows = a.term.rows -| row -| 1;
        if (free_rows < 2) return;
        const cells = browse.previewCells(sz.width, sz.height, a.term.cell_width, a.term.cell_height, @intCast(pane_w), free_rows);
        const side = size_mod.oneSide(sz.width, sz.height, .{ .cols = cells.cols, .rows = cells.rows }, a.term.cell_width, a.term.cell_height, a.term.cell_known);
        try w.print("\x1b[{d};{d}H", .{ row, x });
        const options: renderer.Options = .{
            .columns = side.columns,
            .rows = side.rows,
            .keep_cursor = true,
            .gpa = a.ctx.gpa,
            .cell_width = a.term.cell_width,
            .cell_height = a.term.cell_height,
            .colors = a.display.colors,
            .column = x - 1,
        };
        renderer.render(w, a.display.backend, .{ .file = .{ .data = png, .format = .png } }, options) catch |e| {
            // Only Kitty and iTerm2 read PNG themselves.
            if (e != error.UnsupportedFormat) return;
            const loaded = root.media.image.load.fromBytes(a.ctx.gpa, png) catch return;
            defer loaded.pixels.deinit(a.ctx.gpa);
            renderer.render(w, a.display.backend, .{ .rgba = .{ .width = @intCast(loaded.pixels.width), .height = @intCast(loaded.pixels.height), .data = loaded.pixels.rgba } }, options) catch {};
        };
    }

    fn flush(a: *App, w: *Io.Writer.Allocating) void {
        a.session.write(w.written()) catch {};
        w.clearRetainingCapacity();
    }

    /// Redraw everything, removing any picture first.
    fn redraw(a: *App, full: bool) void {
        var w: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer w.deinit();
        renderer.clear(&w.writer, a.display.backend, .none) catch {};
        a.drawFrame(&w.writer, full) catch return;
        a.flush(&w);
    }

    fn playCurrent(a: *App) vplay.Outcome {
        const e = a.current() orelse return .ok;
        a.load(e);
        const p = e.probe orelse {
            a.setMessage("{s}: not readable as a media file", .{std.fs.path.basename(e.path)});
            return .failed;
        };
        const v = probe_firstVideo(p) orelse {
            a.setMessage("{s}: has no video to play", .{std.fs.path.basename(e.path)});
            return .failed;
        };
        const shown = v.shownSize().?;
        var lay = play.layout(shown.width, shown.height, .{ .cols = a.term.cols, .rows = a.term.rows, .cell_width = a.term.cell_width, .cell_height = a.term.cell_height, .cell_known = a.term.cell_known }, a.max_width);
        const fps = play.chooseRate(null, v.fps, 30);
        var stats: vplay.Stats = .{};
        const characters = if (a.display.backend == .kitty) null else a.display.colors;
        if (characters != null) lay = lay.inCharacters();
        const out = vplay.playLoop(a.ctx, a.session, e.path, v.index, lay, fps, 0, false, a.timeout_ms, &stats, false, .auto, characters);
        switch (out) {
            .refused => a.setMessage("the terminal refused a frame", .{}),
            .no_ffmpeg => a.setMessage("ffmpeg not found", .{}),
            .failed => a.setMessage("could not play {s}", .{std.fs.path.basename(e.path)}),
            else => {},
        }
        return out;
    }
};

fn probe_firstVideo(p: probe.Probe) ?probe.Stream {
    for (p.streams) |s| {
        if (s.kind == .video and s.width != null and s.height != null and s.fps != null) return s;
    }
    return null;
}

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

fn fpsText(buf: []u8, fps: ?f64) []const u8 {
    const v = fps orelse return "";
    return std.fmt.bufPrint(buf, " {d:.0} fps", .{v}) catch "";
}

pub fn main(ctx: cli.Context) u8 {
    var recursive = false;
    var nul = false;
    var from_json = false;
    var max_width: u32 = play.default_max_width;
    var timeout_ms: i32 = 500;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hr0w:t:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "null", .id = '0' },
        .{ .name = "from-json", .id = 1100 },
        .{ .name = "width", .arg = .required, .id = 'w' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "vview (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'r' => recursive = true,
            '0' => nul = true,
            1100 => from_json = true,
            'w' => {
                max_width = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                if (max_width < 16 or max_width > 7680) return badValue(ctx, o.arg.?);
            },
            't' => {
                timeout_ms = std.fmt.parseInt(i32, o.arg.?, 10) catch 0;
                if (timeout_ms < 1 or timeout_ms > 60000) return badValue(ctx, o.arg.?);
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
    if (from_json and operands.len != 0) {
        getopt.usageError(ctx, "--from-json reads standard input and takes no operands", .{});
        return 2;
    }

    var names_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer names_arena.deinit();
    var list: std.ArrayList(Entry) = .empty;
    defer list.deinit(ctx.gpa);
    const stdin_is_tty = Io.File.stdin().isTty(ctx.io) catch true;
    var errors = false;
    if (from_json or (operands.len == 0 and !stdin_is_tty)) {
        const bytes = readStdin(ctx) orelse return 4;
        defer ctx.gpa.free(bytes);
        if (from_json) {
            const files = probe.parseJson(names_arena.allocator(), root.pipeline.asArray(names_arena.allocator(), bytes)) catch {
                safe_text.warn(ctx, "standard input: not a JSON array of media objects as written by vinfo or vgrep --json", .{});
                return 2;
            };
            for (files) |f| list.append(ctx.gpa, .{ .path = f.path, .probe = f.probe, .probe_tried = true, .probe_from_json = true }) catch return oom(ctx);
        } else {
            var parts = std.mem.splitScalar(u8, bytes, if (nul) 0 else '\n');
            while (parts.next()) |name| {
                if (name.len == 0) continue;
                const copy = names_arena.allocator().dupe(u8, name) catch return oom(ctx);
                list.append(ctx.gpa, .{ .path = copy }) catch return oom(ctx);
            }
        }
    } else if (operands.len == 0) {
        addOperand(ctx, &names_arena, &list, ".", recursive, &errors);
    } else for (operands) |path| addOperand(ctx, &names_arena, &list, path, recursive, &errors);
    if (list.items.len == 0) {
        safe_text.warn(ctx, "no videos to browse", .{});
        return 1;
    }
    std.mem.sort(Entry, list.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            return root.files.walk.naturalLess(x.path, y.path);
        }
    }.less);

    // The terminal.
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
        .arena = names_arena.allocator(),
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
    var app: App = .{ .ctx = ctx, .session = &session, .entries = list.items, .files = &files, .display = renderer.Display.of(&detected), .max_width = max_width, .timeout_ms = timeout_ms };
    defer app.visible.deinit(ctx.gpa);
    defer for (app.entries) |*e| {
        if (e.arena) |*ar| ar.deinit();
    };
    app.refilter();
    app.readSize();

    session.write("\x1b[?1049h\x1b[?25l") catch return 4;
    defer session.write("\x1b[?25h\x1b[?1049l") catch {};
    app.redraw(true);

    var pending = true; // the selected video's details and frames are not drawn yet
    var rc: u8 = 0;
    var inbuf: [256]u8 = undefined;
    loop: while (true) {
        const n = session.read(&inbuf, if (pending) 200 else 400) catch |e| {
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
        var play_it = false;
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
                .enter => play_it = true,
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
                    'p' => play_it = true,
                    '/' => {
                        app.typing = true;
                        changed = true;
                    },
                    else => {},
                },
                else => {},
            }
            if (app.sel != old) {
                changed = true;
                app.message_len = 0;
            }
        }
        if (play_it) {
            const out = app.playCurrent();
            if (out == .io or out == .interrupted) break :loop;
            app.readSize();
            app.redraw(true);
            pending = true;
        } else if (changed) {
            app.redraw(false);
            pending = true;
        }
    }
    if (errors and rc == 0) rc = 0;
    return rc;
}

fn readStdin(ctx: cli.Context) ?[]u8 {
    var rbuf: [4096]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(ctx.io, &rbuf);
    return stdin.interface.allocRemaining(ctx.gpa, .limited(256 * 1024 * 1024)) catch {
        safe_text.warn(ctx, "standard input: cannot be read (or is larger than 256 MiB)", .{});
        return null;
    };
}

fn oom(ctx: cli.Context) u8 {
    safe_text.warn(ctx, "out of memory", .{});
    return 4;
}

fn badValue(ctx: cli.Context, arg: []const u8) u8 {
    getopt.usageError(ctx, "invalid value: '{s}'", .{arg});
    return 2;
}

fn addOperand(ctx: cli.Context, names: *std.heap.ArenaAllocator, list: *std.ArrayList(Entry), path: []const u8, recursive: bool, errors: *bool) void {
    var found: std.ArrayList([]const u8) = .empty;
    defer found.deinit(ctx.gpa);
    root.files.walk.collect(ctx.gpa, ctx.io, names.allocator(), &found, path, .{ .recursive = recursive, .matches = &isVideoName }) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, @errorName(e) });
        errors.* = true;
    };
    for (found.items) |file| list.append(ctx.gpa, .{ .path = file }) catch return;
}

test "help names every option" {
    inline for (.{ "--recursive", "--null", "--from-json", "--width", "--timeout" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

test "isVideoName" {
    try std.testing.expect(isVideoName("a/b.MP4"));
    try std.testing.expect(!isVideoName("song.mp3"));
    try std.testing.expect(!isVideoName("mp4"));
}
