// SPDX-License-Identifier: GPL-2.0-or-later
//! themes: browse, preview and try terminal colour themes. Thin frontend over
//! `themes/theme.zig`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const theme = root.themes.theme;
const renderer = root.protocol.renderer;
const input = root.tui.input;
const Session = @import("../../terminal/session.zig").Session;
const Theme = theme.Theme;
const Colors = renderer.ansi.Colors;

const help_text =
    \\Usage: themes [OPTION]... [browse]
    \\       themes [OPTION]... list [WORD]...
    \\       themes [OPTION]... show|apply|export THEME...
    \\       themes reset
    \\Browse, preview and try terminal colour themes. A THEME is a name from the
    \\list, or a file holding a Ghostty, Kitty or Xresources theme.
    \\
    \\browse shows the list with a preview; Enter writes the chosen name, a gives
    \\the terminal its colours, r takes them back. apply gives the terminal a
    \\theme until reset or until the terminal is closed. export writes a theme
    \\in another form.
    \\
    \\  -d, --dir=DIR       also look for themes in DIR (may be repeated)
    \\  -D, --dark          only themes with a dark background
    \\  -L, --light         only themes with a light background
    \\  -f, --format=NAME   export: ghostty (default), kitty or xresources
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 done; 1 no such theme, or none chosen; 2 usage error; 4
    \\terminal or output error.
    \\
    \\Examples:
    \\  themes --dark
    \\  themes apply Dracula
    \\  themes export -f kitty "Gruvbox Dark" > ~/.config/kitty/current-theme.conf
    \\
    \\See themes(1) in the manual (man themes).
    \\
;

const max_file = 1 << 16;

const Action = enum { browse, list, show, apply, @"export", reset };

const Entry = struct { name: []const u8, path: []const u8 };

const Shade = enum { any, dark, light };

pub fn main(ctx: cli.Context) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dirs: std.ArrayList([]const u8) = .empty;
    var shade: Shade = .any;
    var format: theme.Format = .ghostty;

    var p = getopt.Parser.init(ctx, "hd:DLf:", &.{
        .{ .name = "dir", .arg = .required, .id = 'd' },
        .{ .name = "dark", .id = 'D' },
        .{ .name = "light", .id = 'L' },
        .{ .name = "format", .arg = .required, .id = 'f' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "themes (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'd' => dirs.append(arena, o.arg.?) catch return 4,
            'D' => shade = .dark,
            'L' => shade = .light,
            'f' => format = std.meta.stringToEnum(theme.Format, o.arg.?) orelse {
                getopt.usageError(ctx, "invalid format: '{s}' (use ghostty, kitty or xresources)", .{o.arg.?});
                return 2;
            },
            else => unreachable,
        },
    };
    var operands: []const []const u8 = p.operands.items;
    var action: Action = .browse;
    if (operands.len > 0) {
        action = std.meta.stringToEnum(Action, operands[0]) orelse {
            getopt.usageError(ctx, "unknown action '{s}'", .{operands[0]});
            return 2;
        };
        operands = operands[1..];
    }
    switch (action) {
        .browse, .reset => if (operands.len > 0) {
            getopt.usageError(ctx, "extra operand '{s}'", .{operands[0]});
            return 2;
        },
        .show, .apply, .@"export" => if (operands.len == 0) {
            getopt.usageError(ctx, "name a theme (see 'themes list')", .{});
            return 2;
        },
        .list => {},
    }
    if (action == .apply and operands.len > 1) {
        getopt.usageError(ctx, "extra operand '{s}'", .{operands[1]});
        return 2;
    }

    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    if (action == .reset) return send(ctx, arena, hints, null);

    const found = collect(ctx, arena, dirs.items) catch return 4;

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    switch (action) {
        .list => {
            var any = false;
            for (found) |e| {
                if (!wordsIn(e.name, operands)) continue;
                if (shade != .any) {
                    const t = load(ctx, arena, e.path) orelse continue;
                    if (t.dark() != (shade == .dark)) continue;
                }
                w.print("{s}\n", .{e.name}) catch return 4;
                any = true;
            }
            w.flush() catch return 4;
            if (!any) safe_text.warn(ctx, "no themes found", .{});
            return if (any) 0 else 1;
        },
        .show, .@"export", .apply => {
            var status: u8 = 0;
            const colors = renderer.colorsFor(hints);
            for (operands) |name| {
                const t = resolve(ctx, arena, found, name) orelse {
                    safe_text.warn(ctx, "{s}: no such theme, or not a theme file", .{name});
                    status = 1;
                    continue;
                };
                switch (action) {
                    .apply => return send(ctx, arena, hints, t),
                    .@"export" => theme.write(w, t, format) catch return 4,
                    else => {
                        var row: usize = 0;
                        while (row < preview_rows) : (row += 1) {
                            previewRow(w, t, cleaned(arena, name), colors, row) catch return 4;
                            w.writeByte('\n') catch return 4;
                        }
                    },
                }
            }
            w.flush() catch return 4;
            return status;
        },
        .browse => {
            var shown: std.ArrayList(Entry) = .empty;
            var themes: std.ArrayList(Theme) = .empty;
            for (found) |e| {
                const t = load(ctx, arena, e.path) orelse continue;
                if (shade != .any and t.dark() != (shade == .dark)) continue;
                shown.append(arena, e) catch return 4;
                themes.append(arena, t) catch return 4;
            }
            if (shown.items.len == 0) {
                safe_text.warn(ctx, "no themes found; name a directory with --dir", .{});
                return 1;
            }
            const chosen = browse(ctx, arena, hints, shown.items, themes.items) catch |e| {
                if (e == error.NoTerminal) safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{}) else safe_text.warn(ctx, "terminal I/O failed", .{});
                return 4;
            };
            const i = chosen orelse return 1;
            w.print("{s}\n", .{shown.items[i].name}) catch return 4;
            w.flush() catch return 4;
            return 0;
        },
        .reset => unreachable,
    }
}

/// Set the terminal's colours to a theme, or with null put them back.
fn send(ctx: cli.Context, arena: Allocator, hints: root.terminal.capabilities.Hints, t: ?Theme) u8 {
    var session = Session.open(ctx.io) catch {
        safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    defer session.close();
    sequences(arena, &session, hints, t) catch {
        safe_text.warn(ctx, "terminal I/O failed", .{});
        return 4;
    };
    return 0;
}

fn sequences(arena: Allocator, session: *Session, hints: root.terminal.capabilities.Hints, t: ?Theme) !void {
    var out: Io.Writer.Allocating = .init(arena);
    if (t) |colors| try theme.apply(&out.writer, colors) else try theme.reset(&out.writer);
    if (hints.multiplexer != .tmux) return session.write(out.written());
    // tmux keeps colours per pane and knows only some of these; the wrapped
    // copy sets the terminal outside, if passthrough is allowed.
    var wrapped: Io.Writer.Allocating = .init(arena);
    try root.protocol.passthrough.write(&wrapped.writer, .tmux, out.written());
    try session.write(wrapped.written());
}

/// The directories themes are looked for in, nearest first.
fn defaultDirs(ctx: cli.Context, arena: Allocator, out: *std.ArrayList([]const u8)) !void {
    const config: ?[]const u8 = cli.getenv(ctx, "XDG_CONFIG_HOME") orelse
        if (cli.getenv(ctx, "HOME")) |home| try std.fmt.allocPrint(arena, "{s}/.config", .{home}) else null;
    if (config) |c| for ([_][]const u8{ "util-terminal", "ghostty", "kitty" }) |name| {
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}/themes", .{ c, name }));
    };
    if (cli.getenv(ctx, "GHOSTTY_RESOURCES_DIR")) |d| try out.append(arena, try std.fmt.allocPrint(arena, "{s}/themes", .{d}));
    try out.append(arena, "/usr/local/share/ghostty/themes");
    try out.append(arena, "/usr/share/ghostty/themes");
}

/// A name as it may be written to a terminal.
fn cleaned(arena: Allocator, name: []const u8) []const u8 {
    return safe_text.dupe(arena, name, .mark) catch "?";
}

/// Every theme file, by name; where two have one name, the nearest wins.
fn collect(ctx: cli.Context, arena: Allocator, extra: []const []const u8) ![]const Entry {
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.appendSlice(arena, extra);
    try defaultDirs(ctx, arena, &dirs);
    var names: std.array_hash_map.String(void) = .empty;
    var out: std.ArrayList(Entry) = .empty;
    for (dirs.items) |path| {
        var dir = Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch continue;
        defer dir.close(ctx.io);
        var it = dir.iterate();
        while (it.next(ctx.io) catch null) |e| {
            if (e.kind == .directory or e.name[0] == '.') continue;
            var name: []const u8 = e.name;
            for ([_][]const u8{ ".conf", ".theme", ".Xresources" }) |ext| {
                if (std.mem.endsWith(u8, name, ext) and name.len > ext.len) name = name[0 .. name.len - ext.len];
            }
            const kept = cleaned(arena, try arena.dupe(u8, name));
            if ((try names.getOrPut(arena, kept)).found_existing) continue;
            try out.append(arena, .{ .name = kept, .path = try std.fs.path.join(arena, &.{ path, e.name }) });
        }
    }
    std.mem.sort(Entry, out.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.less);
    return out.items;
}

fn load(ctx: cli.Context, arena: Allocator, path: []const u8) ?Theme {
    // Only plain files: reading a pipe or device could hang.
    const stat = Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(max_file)) catch return null;
    const t = theme.parse(text);
    return if (t.empty()) null else t;
}

/// A theme named in the list, or a file.
fn resolve(ctx: cli.Context, arena: Allocator, found: []const Entry, name: []const u8) ?Theme {
    for (found) |e| if (std.mem.eql(u8, e.name, name)) return load(ctx, arena, e.path);
    for (found) |e| if (std.ascii.eqlIgnoreCase(e.name, name)) return load(ctx, arena, e.path);
    return load(ctx, arena, name);
}

fn wordsIn(name: []const u8, words: []const []const u8) bool {
    for (words) |word| if (std.ascii.findIgnoreCase(name, word) == null) return false;
    return true;
}

const preview_rows = 10;
const preview_cols = 48;

const Pen = struct {
    w: *Io.Writer,
    colors: Colors,
    used: usize = 0,

    fn color(p: *Pen, base: u8, c: theme.Rgb) !void {
        switch (p.colors) {
            .truecolor => try p.w.print("\x1b[{d};2;{d};{d};{d}m", .{ base, c.r, c.g, c.b }),
            .palette => try p.w.print("\x1b[{d};5;{d}m", .{ base, renderer.ansi.nearest256(c.r, c.g, c.b) }),
        }
    }

    /// Text in `fg` on `bg`, no further than the preview's width.
    fn text(p: *Pen, fg: theme.Rgb, bg: theme.Rgb, s: []const u8) !void {
        try p.color(38, fg);
        try p.color(48, bg);
        var i: usize = 0;
        while (i < s.len and p.used < preview_cols) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const cp = std.unicode.utf8Decode(s[i..@min(i + n, s.len)]) catch '?';
            const wide: usize = root.tui.screen.width(cp);
            if (p.used + wide > preview_cols) break;
            try p.w.writeAll(s[i..@min(i + n, s.len)]);
            p.used += wide;
            i += n;
        }
    }
};

/// One row of a theme's preview, `preview_cols` wide.
fn previewRow(w: *Io.Writer, t: Theme, name: []const u8, colors: Colors, row: usize) !void {
    const bg = t.get(.background) orelse theme.Rgb{ .r = 0, .g = 0, .b = 0 };
    const fg = t.get(.foreground) orelse theme.Rgb{ .r = 204, .g = 204, .b = 204 };
    const at = struct {
        fn color(th: Theme, i: usize, other: theme.Rgb) theme.Rgb {
            return th.palette[i] orelse other;
        }
    }.color;
    var p: Pen = .{ .w = w, .colors = colors };
    switch (row) {
        0 => {
            try p.text(fg, bg, " ");
            try p.text(fg, bg, name);
        },
        2 => {
            try p.text(at(t, 2, fg), bg, " user@host");
            try p.text(fg, bg, ":");
            try p.text(at(t, 4, fg), bg, "~/src");
            try p.text(fg, bg, "$ ls ");
            const cursor = t.get(.cursor) orelse fg;
            try p.text(t.get(.cursor_text) orelse bg, cursor, " ");
        },
        3 => {
            try p.text(at(t, 12, fg), bg, " build/  ");
            try p.text(at(t, 10, fg), bg, "run.sh  ");
            try p.text(at(t, 13, fg), bg, "photo.png  ");
            try p.text(at(t, 9, fg), bg, "old.tar  ");
            try p.text(fg, bg, "notes");
        },
        4 => {
            try p.text(at(t, 1, fg), bg, " error: ");
            try p.text(fg, bg, "no such file ");
            try p.text(at(t, 3, fg), bg, "warning ");
            try p.text(at(t, 6, fg), bg, "info ");
            try p.text(at(t, 8, fg), bg, "# note");
        },
        5 => {
            try p.text(fg, bg, " plain, ");
            try p.text(t.get(.selection_foreground) orelse bg, t.get(.selection_background) orelse fg, "selected text");
            try p.text(fg, bg, ", plain");
        },
        7, 8 => {
            try p.text(fg, bg, " ");
            const base: usize = if (row == 7) 0 else 8;
            for (0..8) |i| try p.text(fg, at(t, base + i, bg), "     ");
        },
        else => {},
    }
    while (p.used < preview_cols) try p.text(fg, bg, " ");
    try w.writeAll("\x1b[0m");
}

/// The list and preview; returns the index chosen with Enter.
fn browse(ctx: cli.Context, arena: Allocator, hints: root.terminal.capabilities.Hints, entries: []const Entry, themes: []const Theme) !?usize {
    var session = try Session.open(ctx.io);
    defer session.close();
    try session.write("\x1b[?1049h\x1b[?25l\x1b[?7l");
    defer session.write("\x1b[?7h\x1b[?25h\x1b[?1049l") catch {};

    const colors = renderer.colorsFor(hints);
    var visible: std.ArrayList(usize) = .empty;
    var query: [64]u8 = undefined;
    var query_len: usize = 0;
    var typing = false;
    var selected: usize = 0;
    var top: usize = 0;
    var refilter = true;
    var dirty = true;
    var last_size: [2]usize = .{ 0, 0 };
    while (true) {
        if (refilter) {
            visible.clearRetainingCapacity();
            var words: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, query[0..query_len], ' ');
            while (it.next()) |word| try words.append(arena, word);
            for (entries, 0..) |e, i| if (wordsIn(e.name, words.items)) try visible.append(arena, i);
            selected = 0;
            top = 0;
            refilter = false;
        }
        const size = root.terminal.size.query(session.file);
        const cols: usize = if (size) |s| s.cols else 80;
        const rows: usize = if (size) |s| s.rows else 24;
        if (cols != last_size[0] or rows != last_size[1]) dirty = true;
        last_size = .{ cols, rows };
        const height = @max(rows -| 1, 1);
        if (selected < top) top = selected;
        if (selected >= top + height) top = selected - height + 1;

        if (dirty) {
            var out: Io.Writer.Allocating = .init(ctx.gpa);
            defer out.deinit();
            const w = &out.writer;
            try w.writeAll("\x1b[H\x1b[2J");
            // Typed, because @min with a literal gives a type too narrow to add to.
            const list_width: usize = @min(32, cols);
            for (0..height) |y| {
                if (top + y >= visible.items.len) break;
                const name = entries[visible.items[top + y]].name;
                var cut: usize = @min(name.len, list_width -| 1);
                while (cut > 0 and cut < name.len and name[cut] & 0xC0 == 0x80) cut -= 1;
                try w.print("\x1b[{d};1H{s}{s}\x1b[0m", .{ y + 1, if (top + y == selected) "\x1b[7m" else "", name[0..cut] });
            }
            if (visible.items.len > 0 and cols >= list_width + 1 + preview_cols) {
                const i = visible.items[selected];
                for (0..@min(preview_rows, height)) |y| {
                    try w.print("\x1b[{d};{d}H", .{ y + 1, list_width + 2 });
                    try previewRow(w, themes[i], entries[i].name, colors, y);
                }
            }
            var status: [200]u8 = undefined;
            const line = if (typing)
                std.fmt.bufPrint(&status, "/{s}  {d} found", .{ query[0..query_len], visible.items.len }) catch ""
            else
                std.fmt.bufPrint(&status, "Enter choose  a apply  r reset  / filter  q quit  {d}/{d}", .{ selected + 1, visible.items.len }) catch "";
            try w.print("\x1b[{d};1H\x1b[7m{s}\x1b[0m", .{ rows, line[0..@min(line.len, cols)] });
            try session.write(out.written());
            dirty = false;
        }

        var buf: [128]u8 = undefined;
        const n = session.read(&buf, 400) catch |e| {
            if (e == error.Interrupted) return null;
            return e;
        };
        var rest: []const u8 = buf[0..n];
        while (input.next(rest)) |parsed| {
            rest = rest[parsed.len..];
            dirty = true;
            const last = visible.items.len -| 1;
            var key = parsed.key;
            if (typing) switch (key) {
                .char => |c| {
                    if (c >= 0x20 and c < 0x7f and query_len < query.len) {
                        query[query_len] = @intCast(c);
                        query_len += 1;
                        refilter = true;
                    }
                    continue;
                },
                .backspace => {
                    query_len -|= 1;
                    refilter = true;
                    continue;
                },
                .enter => {
                    typing = false;
                    continue;
                },
                .escape => {
                    typing = false;
                    query_len = 0;
                    refilter = true;
                    continue;
                },
                else => {},
            };
            if (key == .char) key = switch (key.char) {
                'j' => .down,
                'k' => .up,
                'g' => .home,
                'G' => .end,
                'q' => return null,
                '/' => {
                    typing = true;
                    continue;
                },
                'a' => {
                    if (visible.items.len > 0) try sequences(arena, &session, hints, themes[visible.items[selected]]);
                    continue;
                },
                'r' => {
                    try sequences(arena, &session, hints, null);
                    continue;
                },
                else => continue,
            };
            switch (key) {
                .up => selected -|= 1,
                .down => selected = @min(selected + 1, last),
                .page_up => selected -|= height,
                .page_down => selected = @min(selected + height, last),
                .home => selected = 0,
                .end => selected = last,
                .enter => if (visible.items.len > 0) return visible.items[selected],
                // Esc first removes a filter.
                .escape => {
                    if (query_len == 0) return null;
                    query_len = 0;
                    refilter = true;
                },
                else => {},
            }
        }
    }
}

test "names are matched by all words" {
    try std.testing.expect(wordsIn("Gruvbox Dark Hard", &.{ "dark", "gruv" }));
    try std.testing.expect(!wordsIn("Gruvbox Light", &.{"dark"}));
}

test "every preview row has one width" {
    for (0..preview_rows) |row| {
        var buf: [4000]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try previewRow(&w, theme.parse("background #000000\n"), "a name that is much too long for the preview, 漢字漢字", .truecolor, row);
        var cells: usize = 0;
        var i: usize = 0;
        const s = w.buffered();
        while (i < s.len) {
            if (s[i] == 0x1b) {
                i = std.mem.indexOfScalarPos(u8, s, i, 'm').? + 1;
                continue;
            }
            const n = try std.unicode.utf8ByteSequenceLength(s[i]);
            cells += root.tui.screen.width(try std.unicode.utf8Decode(s[i..][0..n]));
            i += n;
        }
        try std.testing.expectEqual(@as(usize, preview_cols), cells);
    }
}

test "help text names every option" {
    inline for (.{ "--dir", "--dark", "--light", "--format" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}

test "theme names are cleaned like everywhere else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (safe_text.hostile) |c| try std.testing.expectEqualStrings(c.out, cleaned(arena.allocator(), c.in));
}
