// SPDX-License-Identifier: GPL-2.0-or-later
//! aview: browse and play a collection of audio files in the terminal. A list
//! on the left; the selected file's tags, stream data and cover picture (Kitty
//! graphics) on the right; a queue and playback along the bottom. Tags are
//! read in pure Zig, covers are decoded by the image decoder's child process,
//! sound is decoded by the same child decoders `aplay` uses.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const info_mod = root.media.audio.info;
const cover_mod = root.media.audio.cover;
const decode = root.media.audio.decode;
const ua = root.media.audio.ua;
const wave = root.media.audio.wave;
const image = root.media.image;
const actions = root.files.actions;
const browse = root.media.video.browse;
const renderer = root.protocol.renderer;
const size_mod = root.terminal.size;
const Session = root.terminal.session.Session;

const help_text =
    \\Usage: aview [OPTION]... [FILE|DIRECTORY]...
    \\       aview [OPTION]... --from-json
    \\Browse and play audio: a list, the selected file's tags and cover picture,
    \\a queue and playback. WAV, FLAC and MP3 are decoded without any other
    \\program; other formats need ffmpeg. With no operand, names are read from
    \\standard input, one per line, when it is not a terminal; otherwise the
    \\current directory is used.
    \\
    \\  -r, --recursive     descend into directories
    \\  -0, --null          names on standard input end with NUL, not newline
    \\      --from-json     read the JSON array that ainfo or agrep --json
    \\                        writes from standard input (nothing is read)
    \\      --no-cover      do not draw cover pictures
    \\      --null-device   play to a silent device that keeps real time
    \\                        (for testing; no sound is made)
    \\  -t, --timeout=MS    wait at most MS milliseconds for the terminal
    \\                        (1-60000, default 500)
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Keys: j/k or arrows move, PgUp/PgDn page, g/G first/last, / filter by
    \\words in the name (Enter keeps it, Esc clears it). Enter plays the
    \\selected file and queues the ones below it; a adds the selected file to
    \\the queue, c clears the queue; space or p pauses, n plays the next in the
    \\queue, s stops; q or Esc quits. y copies the file's full path, P quits
    \\and prints it, F2 renames, F8 or Delete moves it to the trash.
    \\
    \\Cover pictures are drawn with Kitty, iTerm2 or Sixel graphics, else made of
    \\characters.
    \\
    \\Exit status: 0 quit normally; 1 nothing to browse; 2 usage error; 4
    \\terminal I/O error.
    \\
    \\Examples:
    \\  aview ~/Music
    \\  agrep --json --artist=Bach -r ~/Music | aview --from-json
    \\  find . -name '*.opus' | aview
    \\
    \\See aview(1) in the manual (man aview).
    \\
;

const audio_extensions = [_][]const u8{
    "wav", "flac", "mp3", "ogg", "oga", "opus", "m4a", "aac", "wma", "aif", "aiff", "ape", "mka", "wv",
};

fn isAudioName(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    for (audio_extensions) |e| {
        if (std.ascii.eqlIgnoreCase(name[dot + 1 ..], e)) return true;
    }
    return false;
}

const max_cached = 24;
const max_cover_bytes = 64 * 1024 * 1024;
/// Longest side of the cover kept in memory, in pixels.
const cover_px = 320;
const chunk_samples = 4096;

const Cover = struct { w: u32, h: u32, rgba: []const u8 };

const Entry = struct {
    path: []const u8,
    /// Moved to the trash while we ran.
    gone: bool = false,
    size: u64 = 0,
    /// Owns `info` (unless from JSON) and `cover`.
    arena: ?std.heap.ArenaAllocator = null,
    info: ?info_mod.Info = null,
    info_tried: bool = false,
    info_from_json: bool = false,
    cover: ?Cover = null,
    cover_tried: bool = false,
};

/// Entries waiting to be played, oldest first.
const Queue = struct {
    items: std.ArrayList(usize) = .empty,
    head: usize = 0,

    fn len(q: *const Queue) usize {
        return q.items.items.len - q.head;
    }

    fn push(q: *Queue, gpa: std.mem.Allocator, i: usize) !void {
        try q.items.append(gpa, i);
    }

    fn pop(q: *Queue) ?usize {
        if (q.len() == 0) return null;
        defer q.head += 1;
        return q.items.items[q.head];
    }

    fn clear(q: *Queue) void {
        q.items.clearRetainingCapacity();
        q.head = 0;
    }

    fn peek(q: *const Queue) ?usize {
        return if (q.len() == 0) null else q.items.items[q.head];
    }
};

const Player = struct {
    stream: decode.Stream,
    out: *ua.Out,
    entry: usize,
    /// The playing file's own tags, so that they do not depend on what the
    /// list has loaded or evicted. `arena` owns them.
    arena: std.heap.ArenaAllocator,
    info: ?info_mod.Info,
    /// Frames handed to the output.
    written: u64 = 0,
    /// The decoder has no more sound.
    ended: bool = false,
    paused: bool = false,
};

const App = struct {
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
    covers: bool,
    display: renderer.Display = .{},
    null_device: bool,
    term: size_mod.Size = undefined,
    player: ?Player = null,
    queue: Queue = .{},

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

    // ---- loading what the pane shows ----

    fn load(a: *App, e: *Entry) void {
        if (e.arena == null) e.arena = std.heap.ArenaAllocator.init(a.ctx.gpa);
        const arena = e.arena.?.allocator();
        if (!e.info_tried) {
            e.info_tried = true;
            if (Io.Dir.cwd().openFile(a.ctx.io, e.path, .{})) |file| {
                defer file.close(a.ctx.io);
                if (file.stat(a.ctx.io)) |st| {
                    e.size = st.size;
                } else |_| {}
                e.info = info_mod.readFile(arena, a.ctx.io, file) catch null;
            } else |_| {}
        }
        if (!e.cover_tried) {
            e.cover_tried = true;
            a.cached += 1;
            if (a.covers and (e.info == null or e.info.?.cover)) e.cover = a.loadCover(arena, e.path);
            if (a.cached > max_cached) a.evictOthers(e);
        }
    }

    fn loadCover(a: *App, arena: std.mem.Allocator, path: []const u8) ?Cover {
        const gpa = a.ctx.gpa;
        const data = Io.Dir.cwd().readFileAlloc(a.ctx.io, path, gpa, .limited(max_cover_bytes)) catch return null;
        defer gpa.free(data);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const c = (cover_mod.find(scratch.allocator(), data) catch return null) orelse return null;
        const loaded = image.load.fromBytes(gpa, c.data) catch return null;
        defer loaded.pixels.deinit(gpa);
        const pw: u32 = @intCast(loaded.pixels.width);
        const ph: u32 = @intCast(loaded.pixels.height);
        const fit = image.scale.fit(pw, ph, cover_px, cover_px);
        if (fit.width < pw and fit.width > 0 and fit.height > 0) {
            const small = image.scale.shrink(gpa, loaded.pixels.rgba, pw, ph, fit.width, fit.height) catch return null;
            defer gpa.free(small);
            return .{ .w = fit.width, .h = fit.height, .rgba = arena.dupe(u8, small) catch return null };
        }
        return .{ .w = pw, .h = ph, .rgba = arena.dupe(u8, loaded.pixels.rgba) catch return null };
    }

    fn evictOthers(a: *App, keep: *Entry) void {
        for (a.entries) |*e| {
            if (e == keep) continue;
            if (e.arena) |*ar| {
                ar.deinit();
                e.arena = null;
                e.cover = null;
                e.cover_tried = false;
                if (!e.info_from_json) {
                    e.info = null;
                    e.info_tried = false;
                }
            }
        }
        a.cached = 1;
    }

    // ---- playback ----

    fn readInfo(a: *App, arena: std.mem.Allocator, path: []const u8) ?info_mod.Info {
        const file = Io.Dir.cwd().openFile(a.ctx.io, path, .{}) catch return null;
        defer file.close(a.ctx.io);
        return info_mod.readFile(arena, a.ctx.io, file) catch null;
    }

    fn openStream(a: *App, path: []const u8) ?decode.Stream {
        const name = std.fs.path.basename(path);
        var head: [16]u8 = undefined;
        const file = Io.Dir.cwd().openFile(a.ctx.io, path, .{}) catch {
            a.setMessage("{s}: cannot be read", .{name});
            return null;
        };
        const n = file.readPositionalAll(a.ctx.io, &head, 0) catch 0;
        file.close(a.ctx.io);
        if (decode.Stream.nativeCandidate(head[0..n])) {
            if (decode.Stream.openNative(path)) |s| return s else |e| switch (e) {
                error.Unsupported => {},
                else => {
                    a.setMessage("{s}: cannot start the decoder", .{name});
                    return null;
                },
            }
        }
        if (decode.Stream.openFfmpeg(a.ctx.io, path)) |s| return s else |e| {
            if (e == error.NotInstalled)
                a.setMessage("{s}: needs ffmpeg to be played", .{name})
            else
                a.setMessage("{s}: cannot start ffmpeg", .{name});
        }
        return null;
    }

    /// Stop what is playing and start entry `idx`.
    fn start(a: *App, idx: usize) bool {
        a.stop();
        const path = a.entries[idx].path;
        var stream = a.openStream(path) orelse return false;
        const out = ua.ua_out_open(stream.rate, stream.channels, @intFromBool(a.null_device)) orelse {
            _ = stream.close(false);
            a.setMessage("cannot open an audio output device", .{});
            return false;
        };
        var arena = std.heap.ArenaAllocator.init(a.ctx.gpa);
        const e = &a.entries[idx];
        const info = if (e.info_from_json) e.info else a.readInfo(arena.allocator(), path);
        a.player = .{ .stream = stream, .out = out, .entry = idx, .arena = arena, .info = info };
        a.message_len = 0;
        return true;
    }

    fn stop(a: *App) void {
        var p = a.player orelse return;
        _ = p.stream.close(p.ended);
        ua.ua_out_close(p.out);
        p.arena.deinit();
        a.player = null;
    }

    /// Play the next queued entry that works; false if the queue ran out.
    fn playNext(a: *App) bool {
        while (a.queue.pop()) |idx| {
            if (!a.entries[idx].gone and a.start(idx)) return true;
        }
        return false;
    }

    fn togglePause(a: *App) void {
        const p = &(a.player orelse return);
        p.paused = !p.paused;
        ua.ua_out_pause(p.out, @intFromBool(p.paused));
    }

    /// Feed the output a little and notice the end of a track. True when the
    /// track changed or playback ended (the screen needs redrawing).
    fn service(a: *App) bool {
        const p = &(a.player orelse return false);
        if (!p.ended and !p.paused) {
            var buf: [chunk_samples]i16 = undefined;
            const got = p.stream.read(&buf);
            if (got == 0) {
                p.ended = true;
            } else {
                _ = ua.ua_out_write(p.out, &buf, got);
                p.written += got;
            }
        }
        if (!(p.ended and !p.paused and ua.ua_out_played(p.out) >= p.written)) return false;
        const name = std.fs.path.basename(a.entries[p.entry].path);
        const silent = p.written == 0;
        const clean = p.stream.close(true);
        ua.ua_out_close(p.out);
        p.arena.deinit();
        a.player = null;
        if (silent)
            a.setMessage("{s}: no audio could be decoded", .{name})
        else if (!clean)
            a.setMessage("{s}: the decoder stopped early; the file may be damaged", .{name});
        _ = a.playNext();
        return true;
    }

    // ---- drawing ----

    fn listWidth(a: *const App) u32 {
        return std.math.clamp(a.term.cols / 3, 20, 48);
    }

    fn listHeight(a: *const App) usize {
        return a.term.rows -| 2;
    }

    fn drawFrame(a: *App, w: *Io.Writer, full: bool) !void {
        if (full) try w.writeAll("\x1b[2J");
        try a.drawList(w);
        try a.drawNow(w);
        try a.drawStatus(w);
        try a.drawPane(w);
    }

    fn drawList(a: *App, w: *Io.Writer) !void {
        const lw = a.listWidth();
        const height = a.listHeight();
        a.top = browse.scrollTop(a.top, a.sel, height, a.visible.items.len);
        const playing: ?usize = if (a.player) |p| p.entry else null;
        var row: usize = 0;
        while (row < height) : (row += 1) {
            try w.print("\x1b[{d};1H", .{row + 1});
            const idx = a.top + row;
            if (idx < a.visible.items.len) {
                const entry_idx = a.visible.items[idx];
                const e = a.entries[entry_idx];
                var nb: [256]u8 = undefined;
                const mark: u8 = if (playing != null and playing.? == entry_idx) '>' else ' ';
                const shown = browse.fitName(nb[0..@min(nb.len, lw - 2)], e.path);
                const selected = idx == a.sel;
                if (selected) try w.writeAll("\x1b[7m");
                try w.writeByte(mark);
                try w.writeAll(shown);
                var pad = lw - 1 - shown.len;
                while (pad > 0) : (pad -= 1) try w.writeByte(' ');
                if (selected) try w.writeAll("\x1b[0m");
            } else {
                var pad = lw;
                while (pad > 0) : (pad -= 1) try w.writeByte(' ');
            }
            try w.writeAll("\x1b[2m|\x1b[0m");
        }
    }

    /// The now-playing line, second from the bottom.
    fn drawNow(a: *App, w: *Io.Writer) !void {
        if (a.term.rows < 3) return;
        try w.print("\x1b[{d};1H\x1b[K", .{a.term.rows - 1});
        const p = a.player orelse return;
        const e = &a.entries[p.entry];
        var right_buf: [96]u8 = undefined;
        var cb1: [24]u8 = undefined;
        var cb2: [24]u8 = undefined;
        const pos = wave.clock(&cb1, @as(f64, @floatFromInt(ua.ua_out_played(p.out))) / @as(f64, @floatFromInt(p.stream.rate)));
        const total: ?f64 = if (p.info != null and p.info.?.duration != null) p.info.?.duration else if (p.stream.total_frames > 0)
            @as(f64, @floatFromInt(p.stream.total_frames)) / @as(f64, @floatFromInt(p.stream.rate))
        else
            null;
        const len_text = if (total) |t| wave.clock(&cb2, t) else "?";
        const right = std.fmt.bufPrint(&right_buf, "{s} / {s}  queue {d} ", .{ pos, len_text, a.queue.len() }) catch "";
        var title_buf: [256]u8 = undefined;
        var nb: [256]u8 = undefined;
        const label: []const u8 = blk: {
            if (p.info) |i| if (i.tags.title) |t| {
                break :blk (if (i.tags.artist) |ar|
                    std.fmt.bufPrint(&title_buf, "{s} - {s}", .{ ar, t })
                else
                    std.fmt.bufPrint(&title_buf, "{s}", .{t})) catch t;
            };
            break :blk std.fs.path.basename(e.path);
        };
        const room = a.term.cols -| right.len -| 12;
        const state: []const u8 = if (p.paused) " Paused  " else " Playing ";
        try w.print("\x1b[1m{s}\x1b[0m{s}", .{ state, browse.fitName(nb[0..@min(nb.len, @max(room, 1))], label) });
        if (a.term.cols > right.len) try w.print("\x1b[{d};{d}H{s}", .{ a.term.rows - 1, a.term.cols - right.len + 1, right });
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
            try w.print("{s}", .{browse.fitText(nb[0..@min(nb.len, room + 1)], " j/k move  Enter play  space pause  a queue  n next  s stop  / filter  q quit")});
        }
        if (a.term.cols > right.len) try w.print("\x1b[{d};{d}H{s}", .{ a.term.rows, a.term.cols - right.len + 1, right });
        try w.writeAll("\x1b[0m");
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
        if (e.info) |i| {
            const t = i.tags;
            row = try a.text(w, row, x, pane_w, "Title", t.title);
            row = try a.text(w, row, x, pane_w, "Artist", t.artist);
            row = try a.text(w, row, x, pane_w, "Album", t.album);
            row = try a.text(w, row, x, pane_w, "Year", t.date);
            row = try a.text(w, row, x, pane_w, "Track", t.track);
            row = try a.text(w, row, x, pane_w, "Genre", t.genre);
            var buf: [200]u8 = undefined;
            var cb: [24]u8 = undefined;
            if (i.duration) |d| row = try a.text(w, row, x, pane_w, "Length", wave.clock(&cb, d));
            row = try a.text(w, row, x, pane_w, "Codec", i.codec);
            if (i.sample_rate) |sr| {
                const s = std.fmt.bufPrint(&buf, "{d} Hz, {d} ch{s}", .{ sr, i.channels orelse 0, if (i.lossless) ", lossless" else "" }) catch "";
                row = try a.text(w, row, x, pane_w, "Sound", s);
            }
            if (i.bit_rate) |br| {
                const s = std.fmt.bufPrint(&buf, "{d} kbit/s", .{br / 1000}) catch "";
                row = try a.text(w, row, x, pane_w, "Rate", s);
            }
            if (e.size > 0) row = try a.text(w, row, x, pane_w, "Size", humanSize(&buf, e.size));
        } else if (e.info_tried) {
            row = try a.text(w, row, x, pane_w, "", "not a recognised audio file (it may still play with ffmpeg)");
        }
        row += 1;
        var r = row;
        while (r < a.term.rows - 1) : (r += 1) try w.print("\x1b[{d};{d}H\x1b[K", .{ r, x });
        if (e.cover) |c| try a.drawCover(w, c, x, row, pane_w);
    }

    fn text(a: *App, w: *Io.Writer, row: u32, x: u32, pane_w: usize, label: []const u8, value: ?[]const u8) !u32 {
        const v = value orelse return row;
        if (v.len == 0 or row >= a.term.rows - 1) return row;
        var nb: [256]u8 = undefined;
        const room = if (pane_w > 9) @min(nb.len, pane_w - 9) else 1;
        try w.print("\x1b[{d};{d}H\x1b[K\x1b[2m{s: <8}\x1b[0m {s}", .{ row, x, label, if (label.len == 0) browse.fitText(nb[0..room], v) else browse.fitName(nb[0..room], v) });
        return row + 1;
    }

    fn drawCover(a: *App, w: *Io.Writer, c: Cover, x: u32, row: u32, pane_w: usize) !void {
        const free_rows = a.term.rows -| row -| 2;
        if (free_rows < 2) return;
        const cells = browse.previewCells(c.w, c.h, a.term.cell_width, a.term.cell_height, @intCast(pane_w), @min(free_rows, 18));
        const side = size_mod.oneSide(c.w, c.h, .{ .cols = cells.cols, .rows = cells.rows }, a.term.cell_width, a.term.cell_height, a.term.cell_known);
        try w.print("\x1b[{d};{d}H", .{ row, x });
        renderer.render(w, a.display.backend, .{ .rgba = .{ .width = c.w, .height = c.h, .data = c.rgba } }, .{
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

    fn flush(a: *App, w: *Io.Writer.Allocating) void {
        a.session.write(w.written()) catch {};
        w.clearRetainingCapacity();
    }

    /// Redraw everything, removing any picture first.
    fn redraw(a: *App, full: bool) void {
        var w: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer w.deinit();
        if (a.covers) renderer.clear(&w.writer, a.display.backend, .none) catch {};
        a.drawFrame(&w.writer, full) catch return;
        a.flush(&w);
    }

    /// Only the now-playing line (the time moves).
    fn redrawNow(a: *App) void {
        var w: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer w.deinit();
        a.drawNow(&w.writer) catch return;
        a.flush(&w);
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

fn msSince(io: Io, since: Io.Timestamp) i64 {
    return @intCast(@divTrunc(since.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds(), 1_000_000));
}

pub fn main(ctx: cli.Context) u8 {
    var recursive = false;
    var nul = false;
    var from_json = false;
    var no_cover = false;
    var null_device = false;
    var timeout_ms: i32 = 500;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hr0t:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "null", .id = '0' },
        .{ .name = "from-json", .id = 1100 },
        .{ .name = "no-cover", .id = 1101 },
        .{ .name = "null-device", .id = 1102 },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "aview (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'r' => recursive = true,
            '0' => nul = true,
            1100 => from_json = true,
            1101 => no_cover = true,
            1102 => null_device = true,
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
    if (from_json and operands.len != 0) {
        getopt.usageError(ctx, "--from-json reads standard input and takes no operands", .{});
        return 2;
    }

    var names_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer names_arena.deinit();
    var list: std.ArrayList(Entry) = .empty;
    defer list.deinit(ctx.gpa);
    const stdin_is_tty = Io.File.stdin().isTty(ctx.io) catch true;
    if (from_json or (operands.len == 0 and !stdin_is_tty)) {
        const bytes = readStdin(ctx) orelse return 4;
        defer ctx.gpa.free(bytes);
        if (from_json) {
            const files = info_mod.parseJson(names_arena.allocator(), root.pipeline.asArray(names_arena.allocator(), bytes)) catch {
                safe_text.warn(ctx, "standard input: not a JSON array of audio objects as written by ainfo or agrep --json", .{});
                return 2;
            };
            for (files) |f| list.append(ctx.gpa, .{ .path = f.path, .size = f.size, .info = f.info, .info_tried = true, .info_from_json = true }) catch return oom(ctx);
        } else {
            var parts = std.mem.splitScalar(u8, bytes, if (nul) 0 else '\n');
            while (parts.next()) |name| {
                if (name.len == 0) continue;
                const copy = names_arena.allocator().dupe(u8, name) catch return oom(ctx);
                list.append(ctx.gpa, .{ .path = copy }) catch return oom(ctx);
            }
        }
    } else if (operands.len == 0) {
        addOperand(ctx, &names_arena, &list, ".", recursive);
    } else for (operands) |path| addOperand(ctx, &names_arena, &list, path, recursive);
    if (list.items.len == 0) {
        safe_text.warn(ctx, "no audio files to browse", .{});
        return 1;
    }
    std.mem.sort(Entry, list.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            return root.files.walk.naturalLess(x.path, y.path);
        }
    }.less);

    // Cover pictures are drawn however the terminal can.
    var display: renderer.Display = .{};
    const covers = !no_cover;
    if (covers) {
        const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
        if (root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms })) |detected| {
            display = renderer.Display.of(&detected);
        } else |e| switch (e) {
            error.Interrupted => return 130,
            else => {
                safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
                return 4;
            },
        }
    }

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
    var app: App = .{ .ctx = ctx, .session = &session, .entries = list.items, .files = &files, .covers = covers, .display = display, .null_device = null_device };
    defer app.visible.deinit(ctx.gpa);
    defer app.queue.items.deinit(ctx.gpa);
    defer app.stop();
    defer for (app.entries) |*e| {
        if (e.arena) |*ar| ar.deinit();
    };
    app.refilter();
    app.readSize();

    session.write("\x1b[?1049h\x1b[?25l") catch return 4;
    defer session.write("\x1b[?25h\x1b[?1049l") catch {};
    app.redraw(true);

    var pending = true; // the selected file's details are not drawn yet
    var rc: u8 = 0;
    var inbuf: [256]u8 = undefined;
    var last_input = Io.Timestamp.now(ctx.io, .awake);
    var last_tick = last_input;
    loop: while (true) {
        const feeding = if (app.player) |pl| !pl.ended and !pl.paused else false;
        const timeout: i32 = if (feeding) 0 else if (app.player != null) 60 else if (pending) 200 else 400;
        const n = session.read(&inbuf, timeout) catch |e| {
            if (e != error.Interrupted) rc = 4;
            break :loop;
        };
        if (app.service()) app.redraw(false);

        if (n == 0) {
            if (msSince(ctx.io, last_tick) >= 250) {
                last_tick = Io.Timestamp.now(ctx.io, .awake);
                const before = app.term;
                app.readSize();
                if (before.cols != app.term.cols or before.rows != app.term.rows) {
                    app.redraw(true);
                    pending = true;
                } else if (app.player != null) app.redrawNow();
            }
            if (pending and msSince(ctx.io, last_input) >= 180) {
                if (app.current()) |e| app.load(e);
                app.redraw(false);
                pending = false;
            }
            continue;
        }
        last_input = Io.Timestamp.now(ctx.io, .awake);
        var changed = false;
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
            const page: isize = @intCast(@max(1, app.term.rows -| 3));
            const old = app.sel;
            switch (k.key) {
                .up => app.sel = browse.move(app.sel, -1, count),
                .down => app.sel = browse.move(app.sel, 1, count),
                .page_up => app.sel = browse.move(app.sel, -page, count),
                .page_down => app.sel = browse.move(app.sel, page, count),
                .home => app.sel = 0,
                .end => app.sel = if (count == 0) 0 else count - 1,
                .enter => {
                    if (count > 0) {
                        app.queue.clear();
                        for (app.visible.items[app.sel + 1 ..]) |idx| app.queue.push(ctx.gpa, idx) catch break;
                        if (!app.start(app.visible.items[app.sel])) _ = app.playNext();
                        changed = true;
                    }
                },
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
                    ' ', 'p' => {
                        app.togglePause();
                        changed = true;
                    },
                    'a' => if (count > 0) {
                        app.queue.push(ctx.gpa, app.visible.items[app.sel]) catch {};
                        app.setMessage("queued: {d}", .{app.queue.len()});
                        // With nothing playing, a queued file starts at once.
                        if (app.player == null) _ = app.playNext();
                        changed = true;
                    },
                    'c' => {
                        app.queue.clear();
                        app.setMessage("queue cleared", .{});
                        changed = true;
                    },
                    'n' => {
                        if (!app.playNext()) app.stop();
                        changed = true;
                    },
                    's' => {
                        app.stop();
                        changed = true;
                    },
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
        if (changed) {
            app.redraw(false);
            pending = true;
        }
    }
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

fn addOperand(ctx: cli.Context, names: *std.heap.ArenaAllocator, list: *std.ArrayList(Entry), path: []const u8, recursive: bool) void {
    var found: std.ArrayList([]const u8) = .empty;
    defer found.deinit(ctx.gpa);
    root.files.walk.collect(ctx.gpa, ctx.io, names.allocator(), &found, path, .{ .recursive = recursive, .matches = &isAudioName }) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, @errorName(e) });
    };
    for (found.items) |file| list.append(ctx.gpa, .{ .path = file }) catch return;
}

test "help names every option" {
    inline for (.{ "--recursive", "--null", "--from-json", "--no-cover", "--null-device", "--timeout" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

test "isAudioName" {
    try std.testing.expect(isAudioName("a/b.FLAC"));
    try std.testing.expect(isAudioName("x.opus"));
    try std.testing.expect(!isAudioName("movie.mp4"));
    try std.testing.expect(!isAudioName("mp3"));
}

test "Queue is first in, first out and clears" {
    const t = std.testing;
    var q: Queue = .{};
    defer q.items.deinit(t.allocator);
    try t.expect(q.pop() == null);
    try q.push(t.allocator, 4);
    try q.push(t.allocator, 7);
    try t.expectEqual(@as(usize, 2), q.len());
    try t.expectEqual(@as(?usize, 4), q.peek());
    try t.expectEqual(@as(?usize, 4), q.pop());
    try t.expectEqual(@as(usize, 1), q.len());
    q.clear();
    try t.expectEqual(@as(usize, 0), q.len());
    try t.expect(q.pop() == null);
    try q.push(t.allocator, 1);
    try t.expectEqual(@as(?usize, 1), q.pop());
}
