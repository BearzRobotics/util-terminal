// SPDX-License-Identifier: GPL-2.0-or-later
//! pview: read PDF documents in a full-screen interface in the manner of
//! MS-DOS Edit: a menu bar, drop-down menus, dialogs, mouse and keys. Pages are
//! shown as text (pictures of pages come with a renderer).

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const document = root.media.document;
const keys = root.tui.input;
const Screen = root.tui.screen.Screen;
const size_mod = root.terminal.size;
const Session = root.terminal.session.Session;

const help_text =
    \\Usage: pview [OPTION]... [FILE]
    \\Read a PDF document in the terminal. Pages are shown as text.
    \\
    \\      --password-file=F   read the password from the first line of F
    \\                            (otherwise it is asked for)
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\F10 or Alt with a menu's first letter opens the menus; the mouse works too.
    \\F1 lists the keys. q or Ctrl-C quits.
    \\
    \\Exit status: 0 quit normally; 1 the file could not be opened; 2 usage
    \\error; 4 terminal I/O error.
    \\
;

const Action = enum { open, info, quit, bookmarks, find, find_next, find_previous, next_page, previous_page, first_page, last_page, go_to, show_keys, about };
const Menus = root.tui.menu.Bar(Action);

const menus = [_]Menus.Menu{
    .{ .title = "File", .items = &.{
        .{ .label = "Open...", .hint = "Ctrl-O", .action = .open },
        .{ .label = "Document info...", .action = .info },
        .{ .label = "Exit", .hint = "q", .action = .quit },
    } },
    .{ .title = "View", .items = &.{
        .{ .label = "Bookmarks...", .hint = "b", .action = .bookmarks },
    } },
    .{ .title = "Search", .items = &.{
        .{ .label = "Find...", .hint = "Ctrl-F", .action = .find },
        .{ .label = "Next match", .hint = "n", .action = .find_next },
        .{ .label = "Previous match", .hint = "N", .action = .find_previous },
    } },
    .{ .title = "Go", .items = &.{
        .{ .label = "Next page", .hint = "]", .action = .next_page },
        .{ .label = "Previous page", .hint = "[", .action = .previous_page },
        .{ .label = "First page", .hint = "Home", .action = .first_page },
        .{ .label = "Last page", .hint = "End", .action = .last_page },
        .{ .label = "Go to page...", .hint = "Ctrl-G", .action = .go_to },
    } },
    .{ .title = "Help", .items = &.{
        .{ .label = "Keys", .hint = "F1", .action = .show_keys },
        .{ .label = "About", .action = .about },
    } },
};

const key_help =
    \\F10, Alt-letter   menus
    \\Up, Down          scroll by a line
    \\PgUp, PgDn, space scroll by a screen, on to the next page
    \\Left, Right       scroll sideways
    \\[  ]              previous, next page
    \\Home, End         first, last page
    \\Ctrl-G            go to a page
    \\Ctrl-F or /       find        n, N  next, previous
    \\b                 bookmarks
    \\Ctrl-O            open        q     quit
;

const Dialog = union(enum) {
    none,
    /// A line to type, for the purpose given.
    prompt: Purpose,
    /// Text to read; any key closes it.
    message: struct { title: []const u8, text: []const u8 },
    bookmarks,

    const Purpose = enum { open, find, go_to, password };
};

const App = struct {
    ctx: cli.Context,
    /// Owns the open document.
    arena: std.heap.ArenaAllocator,
    doc: ?document.pages.Loaded = null,
    path_buf: [4096]u8 = undefined,
    path_len: usize = 0,
    password: document.input.Password = .{},
    typed_password: [256]u8 = undefined,

    page: usize = 0,
    top: usize = 0,
    left: usize = 0,

    bar: Menus = .{ .menus = &menus },
    dialog: Dialog = .none,
    field: [4096]u8 = undefined,
    field_len: usize = 0,
    chosen_mark: usize = 0,

    query: [256]u8 = undefined,
    query_len: usize = 0,
    /// The line of the current match, on the current page.
    match_line: ?usize = null,

    message_buf: [512]u8 = undefined,
    note_buf: [200]u8 = undefined,
    note_len: usize = 0,
    cols: usize = 80,
    rows: usize = 24,
    quit: bool = false,

    fn path(a: *const App) []const u8 {
        return a.path_buf[0..a.path_len];
    }

    fn note(a: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&a.note_buf, fmt, args) catch a.note_buf[0..0];
        a.note_len = s.len;
    }

    fn message(a: *App, title: []const u8, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&a.message_buf, fmt, args) catch "(too long to show)";
        a.dialog = .{ .message = .{ .title = title, .text = s } };
    }

    // ---- the document ----

    /// Open `name`. On failure the document shown before stays.
    fn open(a: *App, name: []const u8) void {
        if (name.len == 0 or name.len > a.path_buf.len) return;
        std.mem.copyForwards(u8, &a.path_buf, name);
        a.path_len = name.len;
        a.load();
    }

    fn load(a: *App) void {
        const gpa = a.ctx.gpa;
        const bytes = Io.Dir.cwd().readFileAlloc(a.ctx.io, a.path(), gpa, .limited(document.input.max_bytes)) catch |e| {
            return a.message("Open", "{s}\n{s}", .{ baseName(a.path()), if (e == error.FileNotFound) "no such file" else "cannot be read" });
        };
        defer gpa.free(bytes);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const outcome = document.pages.load(gpa, arena.allocator(), bytes, a.password.get()) catch {
            arena.deinit();
            return a.message("Open", "out of memory", .{});
        };
        switch (outcome) {
            .loaded => |d| {
                a.arena.deinit();
                a.arena = arena;
                a.doc = d;
                a.page = 0;
                a.top = 0;
                a.left = 0;
                a.match_line = null;
                a.dialog = .none;
            },
            .needs_password => {
                arena.deinit();
                if (a.password.text.len > 0) a.note("that password does not open it", .{});
                a.field_len = 0;
                a.dialog = .{ .prompt = .password };
            },
            .failed => |why| {
                arena.deinit();
                a.message("Open", "{s}\n{s}", .{ baseName(a.path()), why });
            },
        }
    }

    fn pageText(a: *const App) []const u8 {
        const d = a.doc orelse return "";
        return if (a.page < d.pages.len) d.pages[a.page] else "";
    }

    fn lineCount(text: []const u8) usize {
        return std.mem.count(u8, text, "\n") + 1;
    }

    /// Rows that show the page.
    fn viewRows(a: *const App) usize {
        return a.rows -| 3;
    }

    fn goToPage(a: *App, n: usize) void {
        const d = a.doc orelse return;
        if (d.pages.len == 0) return;
        a.page = @min(n, d.pages.len - 1);
        a.top = 0;
        a.left = 0;
        a.match_line = null;
    }

    fn scroll(a: *App, by: isize) void {
        const d = a.doc orelse return;
        const lines = lineCount(a.pageText());
        const last_top = lines -| a.viewRows();
        if (by > 0) {
            if (a.top >= last_top) {
                if (a.page + 1 < d.pages.len) a.goToPage(a.page + 1);
            } else a.top = @min(last_top, a.top + @as(usize, @intCast(by)));
        } else {
            if (a.top == 0) {
                if (a.page > 0) {
                    a.goToPage(a.page - 1);
                    a.top = lineCount(a.pageText()) -| a.viewRows();
                }
            } else a.top -|= @intCast(-by);
        }
    }

    /// Show the next (or previous) line holding the query, wrapping round.
    fn find(a: *App, forward: bool) void {
        const d = a.doc orelse return;
        const q = a.query[0..a.query_len];
        if (q.len == 0 or d.pages.len == 0) return a.startPrompt(.find);
        // Where to start: just past the current match, else the top line.
        var page = a.page;
        var line: isize = if (a.match_line) |m| @as(isize, @intCast(m)) + @as(isize, if (forward) 1 else -1) else @intCast(a.top);
        var visited: usize = 0;
        while (visited <= d.pages.len) : (visited += 1) {
            const text = d.pages[page];
            var it = std.mem.splitScalar(u8, text, '\n');
            var i: isize = 0;
            var best: ?isize = null;
            while (it.next()) |l| : (i += 1) {
                if (std.ascii.findIgnoreCase(l, q) == null) continue;
                if (forward and i >= line) {
                    best = i;
                    break;
                }
                if (!forward and i <= line) best = i;
            }
            if (best) |b| {
                a.page = page;
                a.match_line = @intCast(b);
                const found: usize = @intCast(b);
                if (found < a.top or found >= a.top + a.viewRows() or visited > 0) a.top = found -| a.viewRows() / 3;
                a.left = 0;
                return;
            }
            page = if (forward) (page + 1) % d.pages.len else (page + d.pages.len - 1) % d.pages.len;
            line = if (forward) 0 else std.math.maxInt(isize);
        }
        a.note("not found: {s}", .{q});
    }

    fn startPrompt(a: *App, purpose: Dialog.Purpose) void {
        a.field_len = 0;
        a.dialog = .{ .prompt = purpose };
    }

    fn act(a: *App, action: Action) void {
        switch (action) {
            .open => a.startPrompt(.open),
            .quit => a.quit = true,
            .info => if (a.doc) |d| a.message("Document", "{s}\n\npages:      {d}\nbookmarks:  {d}\n\npinfo(1) shows more.", .{ baseName(a.path()), d.pages.len, d.bookmarks.len }),
            .bookmarks => if (a.doc != null and a.doc.?.bookmarks.len > 0) {
                a.chosen_mark = 0;
                a.dialog = .bookmarks;
            } else a.note("this document has no bookmarks", .{}),
            .find => a.startPrompt(.find),
            .find_next => a.find(true),
            .find_previous => a.find(false),
            .next_page => a.goToPage(a.page + 1),
            .previous_page => a.goToPage(a.page -| 1),
            .first_page => a.goToPage(0),
            .last_page => a.goToPage(std.math.maxInt(usize)),
            .go_to => a.startPrompt(.go_to),
            .show_keys => a.dialog = .{ .message = .{ .title = "Keys", .text = key_help } },
            .about => a.message("About", "pview (util-terminal) {s}\nPDF reading by pdf-zig.", .{root.version}),
        }
    }

    // ---- input ----

    fn handle(a: *App, key: keys.Key) void {
        a.note_len = 0;
        switch (a.dialog) {
            .none => {},
            .prompt => |p| return a.promptKey(p, key),
            .message => {
                const click = key == .mouse and key.mouse.kind == .press;
                if (key != .mouse or click) a.dialog = .none;
                return;
            },
            .bookmarks => return a.bookmarkKey(key),
        }
        switch (a.bar.handle(key, a.cols)) {
            .consumed => return,
            .chosen => |action| return a.act(action),
            .ignored => {},
        }
        const page_step: isize = @intCast(@max(1, a.viewRows() -| 1));
        switch (key) {
            .up => a.scroll(-1),
            .down, .enter => a.scroll(1),
            .page_up => a.scroll(-page_step),
            .page_down => a.scroll(page_step),
            .left => a.left -|= 8,
            .right => a.left = @min(a.left + 8, 4096),
            .home => a.act(.first_page),
            .end => a.act(.last_page),
            .f1 => a.act(.show_keys),
            .f3 => a.act(.find_next),
            .ctrl => |c| switch (c) {
                'o' => a.act(.open),
                'f' => a.act(.find),
                'g' => a.act(.go_to),
                else => {},
            },
            .char => |c| switch (c) {
                'q' => a.quit = true,
                ' ' => a.scroll(page_step),
                ']' => a.act(.next_page),
                '[' => a.act(.previous_page),
                '/' => a.act(.find),
                'n' => a.act(.find_next),
                'N' => a.act(.find_previous),
                'b' => a.act(.bookmarks),
                'j' => a.scroll(1),
                'k' => a.scroll(-1),
                else => {},
            },
            .mouse => |m| switch (m.kind) {
                .wheel_up => a.scroll(-3),
                .wheel_down => a.scroll(3),
                else => {},
            },
            else => {},
        }
    }

    fn promptKey(a: *App, purpose: Dialog.Purpose, key: keys.Key) void {
        switch (key) {
            .escape => a.dialog = .none,
            .enter => a.accept(purpose),
            .backspace => {
                // Remove a whole UTF-8 character.
                while (a.field_len > 0) {
                    a.field_len -= 1;
                    if (a.field[a.field_len] & 0xc0 != 0x80) break;
                }
            },
            .char => |c| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch return;
                if (a.field_len + n > a.field.len) return;
                @memcpy(a.field[a.field_len..][0..n], buf[0..n]);
                a.field_len += n;
            },
            .mouse => |m| if (m.kind == .press) {
                const d = a.promptBox();
                if (m.y != d.y + 4) return;
                if (m.x >= d.x + d.w - 20 and m.x < d.x + d.w - 14) a.accept(purpose);
                if (m.x >= d.x + d.w - 12 and m.x < d.x + d.w - 2) a.dialog = .none;
            },
            else => {},
        }
    }

    fn accept(a: *App, purpose: Dialog.Purpose) void {
        const value = a.field[0..a.field_len];
        a.dialog = .none;
        switch (purpose) {
            .open => if (value.len > 0) {
                a.password.text = "";
                a.open(value);
            },
            .password => {
                const n = @min(value.len, a.typed_password.len);
                @memcpy(a.typed_password[0..n], value[0..n]);
                a.password.text = a.typed_password[0..n];
                a.load();
            },
            .find => if (value.len > 0) {
                const n = @min(value.len, a.query.len);
                @memcpy(a.query[0..n], value[0..n]);
                a.query_len = n;
                a.match_line = null;
                a.find(true);
            },
            .go_to => {
                const n = std.fmt.parseInt(usize, value, 10) catch 0;
                if (n >= 1 and a.doc != null and n <= a.doc.?.pages.len) a.goToPage(n - 1) else a.note("no such page: {s}", .{value});
            },
        }
    }

    fn bookmarkKey(a: *App, key: keys.Key) void {
        const marks = a.doc.?.bookmarks;
        const d = a.listBox();
        const visible = d.h - 2;
        switch (key) {
            .escape => a.dialog = .none,
            .up => a.chosen_mark -|= 1,
            .down => a.chosen_mark = @min(a.chosen_mark + 1, marks.len - 1),
            .page_up => a.chosen_mark -|= visible,
            .page_down => a.chosen_mark = @min(a.chosen_mark + visible, marks.len - 1),
            .home => a.chosen_mark = 0,
            .end => a.chosen_mark = marks.len - 1,
            .enter => a.pickBookmark(a.chosen_mark),
            .mouse => |m| switch (m.kind) {
                .wheel_up => a.chosen_mark -|= 1,
                .wheel_down => a.chosen_mark = @min(a.chosen_mark + 1, marks.len - 1),
                .press => {
                    const inside = m.x > d.x and m.x + 1 < d.x + d.w and m.y > d.y and m.y + 1 < d.y + d.h;
                    if (!inside) {
                        a.dialog = .none;
                        return;
                    }
                    const i = a.listTop(visible) + (m.y - d.y - 1);
                    if (i < marks.len) a.pickBookmark(i);
                },
                else => {},
            },
            else => {},
        }
    }

    fn pickBookmark(a: *App, i: usize) void {
        a.goToPage(a.doc.?.bookmarks[i].page);
        a.dialog = .none;
    }

    // ---- drawing ----

    const Rect = struct { x: usize, y: usize, w: usize, h: usize };

    fn promptBox(a: *const App) Rect {
        const w = @min(a.cols, 60);
        return .{ .x = (a.cols - w) / 2, .y = (a.rows -| 6) / 2, .w = w, .h = 6 };
    }

    fn listBox(a: *const App) Rect {
        const w = @min(a.cols, 64);
        const count = if (a.doc) |d| d.bookmarks.len else 0;
        const h = @max(3, @min(count + 2, a.rows -| 4));
        return .{ .x = (a.cols - w) / 2, .y = (a.rows -| h) / 2, .w = w, .h = h };
    }

    fn listTop(a: *const App, visible: usize) usize {
        return a.chosen_mark -| (visible -| 1);
    }

    fn draw(a: *App, s: *Screen) void {
        s.fill(0, 0, s.cols, s.rows, ' ', .text);
        a.drawPage(s);
        a.drawStatus(s);
        a.bar.draw(s);
        switch (a.dialog) {
            .none => {},
            .prompt => |p| a.drawPrompt(s, p),
            .message => |m| drawMessage(s, m.title, m.text),
            .bookmarks => a.drawBookmarks(s),
        }
    }

    fn drawPage(a: *App, s: *Screen) void {
        s.fill(0, 1, s.cols, 1, '─', .text);
        const name: []const u8 = if (a.doc != null) baseName(a.path()) else "no document";
        const at = (s.cols -| (@min(name.len, s.cols -| 4) + 2)) / 2;
        s.put(at, 1, ' ', .bar);
        const used = s.text(at + 1, 1, s.cols -| 4, name, .bar, 0);
        s.put(at + 1 + used, 1, ' ', .bar);
        if (a.doc == null) {
            _ = s.text(2, 3, s.cols -| 4, "Press Ctrl-O to open a PDF, F10 for the menus.", .text, 0);
            return;
        }
        const q = a.query[0..a.query_len];
        var lines = std.mem.splitScalar(u8, a.pageText(), '\n');
        var i: usize = 0;
        while (lines.next()) |line| : (i += 1) {
            if (i < a.top) continue;
            const row = i - a.top;
            if (row >= a.viewRows()) break;
            _ = s.text(1, 2 + row, s.cols -| 3, line, .text, a.left);
            // Mark the matches on screen.
            if (q.len == 0) continue;
            var from: usize = 0;
            while (std.ascii.findIgnoreCasePos(line, from, q)) |hit| : (from = hit + q.len) {
                var column: usize = 0;
                var j: usize = 0;
                while (j < hit + q.len) {
                    const n = std.unicode.utf8ByteSequenceLength(line[j]) catch 1;
                    const cp = std.unicode.utf8Decode(line[j..@min(line.len, j + n)]) catch '?';
                    const w: usize = root.tui.screen.width(cp);
                    if (j >= hit and column >= a.left and column - a.left < s.cols -| 3) {
                        for (0..w) |k| {
                            const x = 1 + column - a.left + k;
                            if (x < s.cols) s.cells[(2 + row) * s.cols + x].style = if (a.match_line == i) .selected else .highlight;
                        }
                    }
                    column += w;
                    j += n;
                }
            }
        }
        // Scroll bar.
        const total = lineCount(a.pageText());
        const view = a.viewRows();
        if (total > view and view > 2) {
            s.fill(s.cols - 1, 2, 1, view, '░', .bar);
            s.put(s.cols - 1, 2 + a.top * (view - 1) / (total - view), '█', .bar);
        }
    }

    fn drawStatus(a: *App, s: *Screen) void {
        const y = s.rows -| 1;
        s.fill(0, y, s.cols, 1, ' ', .status);
        var buf: [96]u8 = undefined;
        const right = if (a.doc) |d|
            std.fmt.bufPrint(&buf, "Page {d}/{d}  Line {d} ", .{ a.page + 1, d.pages.len, a.top + 1 }) catch ""
        else
            "";
        const left: []const u8 = if (a.note_len > 0) a.note_buf[0..a.note_len] else "F1 Keys  F10 Menu  Ctrl-F Find  q Quit";
        _ = s.text(1, y, s.cols -| (right.len + 2), left, .status, 0);
        _ = s.text(s.cols -| right.len, y, right.len, right, .status, 0);
    }

    fn drawPrompt(a: *App, s: *Screen, purpose: Dialog.Purpose) void {
        const d = a.promptBox();
        const title: []const u8, const label: []const u8 = switch (purpose) {
            .open => .{ "Open", "File name:" },
            .find => .{ "Find", "Find text (case is ignored):" },
            .go_to => .{ "Go to page", "Page number:" },
            .password => .{ "Password", "This document is encrypted. Password:" },
        };
        s.box(d.x, d.y, d.w, d.h, title, .dialog);
        _ = s.text(d.x + 2, d.y + 1, d.w -| 4, label, .dialog, 0);
        const room = d.w -| 4;
        s.fill(d.x + 2, d.y + 2, room, 1, ' ', .field);
        var stars: [256]u8 = undefined;
        var value: []const u8 = a.field[0..a.field_len];
        if (purpose == .password) {
            const n = @min(std.unicode.utf8CountCodepoints(value) catch value.len, stars.len);
            @memset(stars[0..n], '*');
            value = stars[0..n];
        }
        // The end of a long value stays in view.
        const shown = std.unicode.utf8CountCodepoints(value) catch value.len;
        const used = s.text(d.x + 2, d.y + 2, room -| 1, value, .field, shown -| (room -| 1));
        s.put(d.x + 2 + used, d.y + 2, '_', .field);
        _ = s.text(d.x + d.w -| 20, d.y + 4, 6, "< OK >", .dialog, 0);
        _ = s.text(d.x + d.w -| 12, d.y + 4, 10, "< Cancel >", .dialog, 0);
    }

    fn drawBookmarks(a: *App, s: *Screen) void {
        const d = a.listBox();
        const marks = a.doc.?.bookmarks;
        s.box(d.x, d.y, d.w, d.h, "Bookmarks", .dialog);
        const visible = d.h - 2;
        const top = a.listTop(visible);
        for (0..visible) |row| {
            const i = top + row;
            if (i >= marks.len) break;
            const style: root.tui.screen.Style = if (i == a.chosen_mark) .selected else .dialog;
            s.fill(d.x + 1, d.y + 1 + row, d.w - 2, 1, ' ', style);
            const indent = @min(@as(usize, marks[i].depth) * 2, d.w / 2);
            _ = s.text(d.x + 2 + indent, d.y + 1 + row, d.w -| (indent + 10), marks[i].title, style, 0);
            var buf: [16]u8 = undefined;
            const number = std.fmt.bufPrint(&buf, "{d}", .{marks[i].page + 1}) catch "";
            _ = s.text(d.x + d.w -| (number.len + 2), d.y + 1 + row, number.len, number, style, 0);
        }
    }

    fn drawMessage(s: *Screen, title: []const u8, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var widest: usize = 20;
        var count: usize = 0;
        while (lines.next()) |l| : (count += 1) widest = @max(widest, l.len);
        const w = @min(s.cols, widest + 4);
        const h = @min(s.rows, count + 4);
        const x = (s.cols - w) / 2;
        const y = (s.rows - h) / 2;
        s.box(x, y, w, h, title, .dialog);
        lines.reset();
        var row: usize = 0;
        while (lines.next()) |l| : (row += 1) {
            if (row + 3 >= h) break;
            _ = s.text(x + 2, y + 1 + row, w -| 4, l, .dialog, 0);
        }
        _ = s.text(x + (w -| 6) / 2, y + h -| 2, 6, "< OK >", .selected, 0);
    }
};

fn baseName(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

const enter_screen = "\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h";
const leave_screen = "\x1b[?1006l\x1b[?1000l\x1b[?25h\x1b[?1049l";

pub fn main(ctx: cli.Context) u8 {
    var password: document.input.Password = .{};
    var password_file: ?[]const u8 = null;
    var p = getopt.Parser.init(ctx, "", &.{
        .{ .name = "password-file", .arg = .required, .id = 1100 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "pview (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            1100 => password_file = o.arg.?,
            else => unreachable,
        },
    };
    if (p.operands.items.len > 1) {
        getopt.usageError(ctx, "extra operand '{s}'", .{p.operands.items[1]});
        return 2;
    }
    if (password_file) |f| if (!password.fromFile(ctx, f)) return 2;

    var session = Session.open(ctx.io) catch {
        cli.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    defer session.close();

    const app = ctx.gpa.create(App) catch return 4;
    defer ctx.gpa.destroy(app);
    app.* = .{ .ctx = ctx, .arena = .init(ctx.gpa) };
    defer app.arena.deinit();
    // `password.text` points into `password.buf`, which outlives the app.
    app.password.text = password.text;

    var screen: Screen = .{};
    defer screen.deinit(ctx.gpa);
    var out: Io.Writer.Allocating = .init(ctx.gpa);
    defer out.deinit();
    const colour = cli.getenv(ctx, "NO_COLOR") == null;

    if (p.operands.items.len == 1) app.open(p.operands.items[0]);
    // A file named on the command line that cannot be opened at all ends the
    // program, with the reason where it can be read afterwards.
    if (p.operands.items.len == 1 and app.doc == null and app.dialog == .message) {
        cli.warn(ctx, "{s}: cannot be opened", .{p.operands.items[0]});
        return 1;
    }

    session.write(enter_screen) catch return 4;
    defer session.write(leave_screen) catch {};

    var dirty = true;
    var inbuf: [1024]u8 = undefined;
    while (!app.quit) {
        const term = size_mod.query(session.file);
        const cols: usize = if (term) |t| t.cols else 80;
        const rows: usize = if (term) |t| t.rows else 24;
        if (cols != screen.cols or rows != screen.rows) {
            screen.resize(ctx.gpa, cols, rows) catch return 4;
            app.cols = cols;
            app.rows = rows;
            dirty = true;
        }
        if (dirty) {
            app.draw(&screen);
            out.clearRetainingCapacity();
            // Synchronized output (mode 2026), ignored where unknown.
            out.writer.writeAll("\x1b[?2026h") catch return 4;
            screen.write(&out.writer, colour) catch return 4;
            out.writer.writeAll("\x1b[?2026l") catch return 4;
            session.write(out.written()) catch return 4;
            dirty = false;
        }
        const n = session.read(&inbuf, 250) catch |e| return if (e == error.Interrupted) 0 else 4;
        var rest: []const u8 = inbuf[0..n];
        while (keys.next(rest)) |k| {
            rest = rest[k.len..];
            app.handle(k.key);
            dirty = true;
            if (app.quit) break;
        }
    }
    return 0;
}

test "help names the options" {
    try std.testing.expect(std.mem.indexOf(u8, help_text, "--password-file") != null);
}
