// SPDX-License-Identifier: GPL-2.0-or-later
//! pview: read PDF documents in a full-screen interface in the manner of
//! MS-DOS Edit: a menu bar, drop-down menus, dialogs, mouse and keys. Pages are
//! shown as pictures where the terminal has Kitty graphics, else as text.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const document = root.media.document;
const match_marks = document.marks;
const keys = root.tui.input;
const Screen = root.tui.screen.Screen;
const size_mod = root.terminal.size;
const Session = root.terminal.session.Session;
const kitty = root.protocol.kitty_graphics;
const renderer = root.protocol.renderer;
const transfer = root.terminal.transfer;
const kg = root.terminal.verify.kitty_graphics;

const help_text =
    \\Usage: pview [OPTION]... [FILE]
    \\Read a PDF document in the terminal. Pages are shown as pictures if the
    \\terminal has Kitty graphics, otherwise as text.
    \\
    \\  -t, --text              show pages as text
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

const Action = enum { open, info, quit, fit_page, fit_width, as_text, bookmarks, find, find_next, find_previous, next_page, previous_page, first_page, last_page, go_to, show_keys, about };
const Menus = root.tui.menu.Bar(Action);

const menus = [_]Menus.Menu{
    .{ .title = "File", .items = &.{
        .{ .label = "Open...", .hint = "Ctrl-O", .action = .open },
        .{ .label = "Document info...", .action = .info },
        .{ .label = "Exit", .hint = "q", .action = .quit },
    } },
    .{ .title = "View", .items = &.{
        .{ .label = "Page", .hint = "p", .action = .fit_page },
        .{ .label = "Width", .hint = "w", .action = .fit_width },
        .{ .label = "Text", .hint = "t", .action = .as_text },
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
    \\Esc               remove the search marks
    \\p  w  t           whole page, page width, text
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

const Mode = enum { page, width, text };

/// Pages whose text is read at once while searching.
const search_batch = 32;

/// Most blocks a picture is cut into; a menu or dialog needs at most four.
const max_blocks = 16;

/// The picture the terminal holds, and what it was made for.
const Shown = struct {
    page: usize,
    mode: Mode,
    cols: usize,
    rows: usize,
    cell_width: u32,
    cell_height: u32,
    width: u32 = 0,
    height: u32 = 0,
    /// False when the page could not be drawn.
    ok: bool = false,
    /// What is marked on it: a hash of the text searched for (0 for none) and
    /// the line of the current match.
    marked: u64 = 0,
    line: ?usize = null,

    /// Whether the page drawn for `a` is the one `b` needs.
    fn sameDrawing(a: Shown, b: Shown) bool {
        return a.page == b.page and a.mode == b.mode and a.cols == b.cols and a.rows == b.rows and
            a.cell_width == b.cell_width and a.cell_height == b.cell_height;
    }

    fn sameRequest(a: Shown, b: Shown) bool {
        return a.sameDrawing(b) and a.marked == b.marked and std.meta.eql(a.line, b.line);
    }
};

const App = struct {
    ctx: cli.Context,
    session: *Session,
    /// How pictures are sent; null when the terminal shows none.
    method: ?transfer.Method = null,
    mode: Mode = .text,
    cell_width: u32 = size_mod.default_cell_width,
    cell_height: u32 = size_mod.default_cell_height,
    cell_known: bool = false,
    /// The id of the picture held. A new one goes under the other id of the
    /// pair, while the old stays on screen, so a page turn does not flash.
    image_id: u32 = 2,
    stale_id: ?u32 = null,
    shown: ?Shown = null,
    /// The page as drawn, without marks, so that moving between matches does
    /// not draw it again.
    drawn: ?document.raster.Picture = null,
    /// The places of the text searched for on one page.
    spans: []match_marks.Span = &.{},
    spans_page: usize = 0,
    spans_key: u64 = 0,
    /// The file as read, for drawing pages.
    bytes: []const u8 = "",
    /// Owns the open document.
    arena: std.heap.ArenaAllocator,
    doc: ?document.pages.Loaded = null,
    /// The text of each page, once read.
    texts: []?[]const u8 = &.{},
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
    /// Whether matches are marked on the page.
    marking: bool = false,
    /// Set to scroll the picture to the current match once it is drawn.
    reveal: bool = false,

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
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const bytes = Io.Dir.cwd().readFileAlloc(a.ctx.io, a.path(), arena.allocator(), .limited(document.input.max_bytes)) catch |e| {
            arena.deinit();
            return a.message("Open", "{s}\n{s}", .{ baseName(a.path()), if (e == error.FileNotFound) "no such file" else "cannot be read" });
        };
        const outcome = document.pages.load(gpa, arena.allocator(), bytes, a.password.get()) catch {
            arena.deinit();
            return a.message("Open", "out of memory", .{});
        };
        switch (outcome) {
            .loaded => |d| {
                const texts = arena.allocator().alloc(?[]const u8, d.page_count) catch {
                    arena.deinit();
                    return a.message("Open", "out of memory", .{});
                };
                @memset(texts, null);
                a.arena.deinit();
                a.texts = texts;
                a.arena = arena;
                a.doc = d;
                a.bytes = bytes;
                a.forgetPicture();
                a.page = 0;
                a.top = 0;
                a.left = 0;
                a.match_line = null;
                a.marking = false;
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

    /// The current page's text, if `needText` has read it.
    fn pageText(a: *const App) []const u8 {
        return if (a.page < a.texts.len) a.texts[a.page] orelse "" else "";
    }

    /// Read the text of `count` pages from `first`, where not yet read.
    fn needText(a: *App, first: usize, count: usize) void {
        document.pages.fetch(a.ctx.gpa, a.arena.allocator(), a.bytes, a.password.get(), first, count, a.texts) catch {};
    }

    /// Say on the status line that something slow has started.
    fn busy(a: *App, what: []const u8) void {
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "\x1b[{d};1H\x1b[0;7m {s} \x1b[0m", .{ a.rows, what }) catch return;
        a.session.write(line) catch {};
    }

    fn lineCount(text: []const u8) usize {
        return std.mem.count(u8, text, "\n") + 1;
    }

    /// Rows that show the page.
    fn viewRows(a: *const App) usize {
        return a.rows -| 3;
    }

    /// Lines of the page as text, or rows its picture takes.
    fn contentRows(a: *const App) usize {
        if (a.mode == .text) return lineCount(a.pageText());
        const s = a.shown orelse return 0;
        if (!s.ok or s.page != a.page or s.mode != a.mode) return 0;
        return (s.height + s.cell_height - 1) / s.cell_height;
    }

    // ---- the picture ----

    fn forgetPicture(a: *App) void {
        if (a.drawn) |d| d.deinit(a.ctx.gpa);
        a.drawn = null;
        a.ctx.gpa.free(a.spans);
        a.spans = &.{};
        a.spans_key = 0;
        a.shown = null;
    }

    /// What is to be marked now: 0 for nothing.
    fn markKey(a: *const App) u64 {
        if (!a.marking or a.query_len == 0) return 0;
        return std.hash.Wyhash.hash(0, a.query[0..a.query_len]) | 1;
    }

    /// Find the places to mark on the current page, if not already known.
    fn locateMarks(a: *App) void {
        const key = a.markKey();
        if (key == a.spans_key and a.page == a.spans_page) return;
        a.ctx.gpa.free(a.spans);
        a.spans = &.{};
        a.spans_key = key;
        a.spans_page = a.page;
        if (key != 0) a.spans = match_marks.locate(a.ctx.gpa, a.bytes, a.password.get(), a.page, a.query[0..a.query_len]) catch &.{};
    }

    /// Draw the current page, mark it and give it to the terminal, if what it
    /// holds is not already that.
    fn preparePicture(a: *App) void {
        if (a.mode == .text or a.doc == null) return;
        const want: Shown = .{ .page = a.page, .mode = a.mode, .cols = a.cols, .rows = a.rows, .cell_width = a.cell_width, .cell_height = a.cell_height, .marked = a.markKey(), .line = if (a.marking) a.match_line else null };
        if (a.shown) |s| if (s.sameRequest(want)) return;
        const gpa = a.ctx.gpa;
        const redraw = a.drawn == null or a.shown == null or !a.shown.?.sameDrawing(want);
        a.shown = want;
        if (redraw) {
            if (a.drawn) |d| d.deinit(gpa);
            const area_width: u32 = @intCast((a.cols -| 2) * a.cell_width);
            const area_height: u32 = @intCast(a.viewRows() * a.cell_height);
            const bounds: document.raster.Bounds = .{ .width = area_width, .height = if (a.mode == .page) area_height else 0 };
            a.drawn = document.raster.page(gpa, a.bytes, a.password.get(), a.page, bounds) catch null;
        }
        const picture = a.drawn orelse return;
        a.locateMarks();
        var marked: ?[]u8 = null;
        defer if (marked) |m| gpa.free(m);
        if (a.spans.len > 0) {
            marked = gpa.dupe(u8, picture.rgba) catch null;
            if (marked) |m| match_marks.paint(m, picture.width, picture.height, a.spans, want.line);
        }
        var prepared = transfer.Prepared.init(a.ctx.io, gpa, a.method.?, picture.width, picture.height, marked orelse picture.rgba);
        defer prepared.deinit(a.ctx.io, gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const id = a.image_id ^ 1;
        renderer.render(&out.writer, .kitty, prepared.image(), .{ .store = id, .reply_id = id }) catch return;
        // The reply also says the shared memory object has been read.
        var reply_buf: [1024]u8 = undefined;
        const reply = kg.exchange(a.session, out.written(), .{ .idle_timeout_ms = 3000 }, id, null, &reply_buf) catch return;
        if (reply) |r| if (!r.ok) return;
        a.stale_id = a.image_id;
        a.image_id = id;
        a.shown.?.width = picture.width;
        a.shown.?.height = picture.height;
        a.shown.?.ok = true;
        a.top = @min(a.top, a.contentRows() -| a.viewRows());
    }

    /// Scroll the picture so that the current match is on screen. If its
    /// place is not known, quote its line instead.
    fn revealMatch(a: *App) void {
        if (!a.reveal) return;
        a.reveal = false;
        const line = a.match_line orelse return;
        const s = a.shown orelse return;
        if (a.mode == .text or !s.ok) return;
        a.needText(a.page, 1);
        for (a.spans) |span| {
            if (span.line != line) continue;
            const r = match_marks.pixels(span, s.width, s.height);
            const first = r.y0 / s.cell_height;
            const last = (r.y1 -| 1) / s.cell_height;
            if (first < a.top or last >= a.top + a.viewRows())
                a.top = @min(first -| a.viewRows() / 3, a.contentRows() -| a.viewRows());
            return;
        }
        var lines = std.mem.splitScalar(u8, a.pageText(), '\n');
        var i: usize = 0;
        while (lines.next()) |l| : (i += 1) if (i == line) return a.note("page {d}: {s}", .{ a.page + 1, l[0..@min(l.len, 150)] });
    }

    const Area = struct { x: usize, y: usize, cols: usize, rows: usize };

    /// The cells the picture covers.
    fn pictureArea(a: *const App) ?Area {
        if (a.mode == .text) return null;
        const s = a.shown orelse return null;
        if (!s.ok) return null;
        const cols = @min((s.width + s.cell_width - 1) / s.cell_width, a.cols);
        const rows = @min(a.contentRows() -| a.top, a.viewRows());
        if (cols == 0 or rows == 0) return null;
        return .{ .x = (a.cols - cols) / 2, .y = 2, .cols = cols, .rows = rows };
    }

    /// Show the held picture on the cells left for it, or take it off the
    /// screen. It is placed in blocks that go round menus and dialogs, so it
    /// does not matter whether the terminal can draw a picture under text
    /// (dkconsole draws every picture above it).
    fn placePicture(a: *App, w: *Io.Writer, screen: *const Screen) Io.Writer.Error!void {
        if (a.method == null) return;
        // The picture shown before goes once the new one is in place.
        defer if (a.stale_id) |old| {
            kitty.writeDeleteImage(w, old, true, .none) catch {};
            a.stale_id = null;
        };
        // Delete the placements but keep the picture (d=i).
        try w.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{a.image_id});
        const area = a.pictureArea() orelse return;
        const s = a.shown.?;
        var out: [max_blocks]root.tui.screen.Rect = undefined;
        const found = screen.blocks(.{ .x = area.x, .y = area.y, .cols = area.cols, .rows = area.rows }, .page, &out);
        for (found, 1..) |b, n| {
            const x: u32 = @intCast((b.x - area.x) * s.cell_width);
            const y: u32 = @intCast((a.top + b.y - area.y) * s.cell_height);
            if (x >= s.width or y >= s.height) continue;
            try w.print("\x1b[{d};{d}H", .{ b.y + 1, b.x + 1 });
            try kitty.writePlace(w, a.image_id, .{
                .placement_id = @intCast(n),
                .crop = .{
                    .x = x,
                    .y = y,
                    .width = @min(s.width - x, @as(u32, @intCast(b.cols)) * s.cell_width),
                    .height = @min(s.height - y, @as(u32, @intCast(b.rows)) * s.cell_height),
                },
                // With a guessed cell size, let the terminal scale to the cells.
                .columns = if (a.cell_known) null else @intCast(b.cols),
                .rows = if (a.cell_known) null else @intCast(b.rows),
            }, .none);
        }
    }

    fn setMode(a: *App, mode: Mode) void {
        if (mode != .text and a.method == null) return a.note("this terminal shows no pictures", .{});
        a.mode = mode;
        a.top = 0;
        a.left = 0;
        // Keep the current match in view.
        if (a.match_line) |line| {
            if (mode == .text) a.top = line -| a.viewRows() / 3 else a.reveal = true;
        }
    }

    fn goToPage(a: *App, n: usize) void {
        const d = a.doc orelse return;
        if (d.page_count == 0) return;
        a.page = @min(n, d.page_count - 1);
        a.top = 0;
        a.left = 0;
        a.match_line = null;
    }

    fn scroll(a: *App, by: isize) void {
        const d = a.doc orelse return;
        const lines = a.contentRows();
        const last_top = lines -| a.viewRows();
        if (by > 0) {
            if (a.top >= last_top) {
                if (a.page + 1 < d.page_count) a.goToPage(a.page + 1);
            } else a.top = @min(last_top, a.top + @as(usize, @intCast(by)));
        } else {
            if (a.top == 0) {
                if (a.page > 0) {
                    a.goToPage(a.page - 1);
                    // A picture's height is known once drawn, which
                    // brings this back into range.
                    if (a.mode == .text) a.needText(a.page, 1);
                    a.top = if (a.mode == .text) lineCount(a.pageText()) -| a.viewRows() else std.math.maxInt(u32);
                }
            } else a.top -|= @intCast(-by);
        }
    }

    /// Show the next (or previous) line holding the query, wrapping round.
    fn find(a: *App, forward: bool) void {
        const d = a.doc orelse return;
        const q = a.query[0..a.query_len];
        if (q.len == 0 or d.page_count == 0) return a.startPrompt(.find);
        a.marking = true;
        // Where to start: just past the current match, else the top line of
        // text, or the whole page when it is a picture.
        var page = a.page;
        const unmatched: isize = if (a.mode == .text) @intCast(a.top) else if (forward) 0 else std.math.maxInt(isize);
        var line: isize = if (a.match_line) |m| @as(isize, @intCast(m)) + @as(isize, if (forward) 1 else -1) else unmatched;
        var visited: usize = 0;
        while (visited <= d.page_count) : (visited += 1) {
            if (a.texts[page] == null) {
                a.busy("Searching...");
                // Read ahead in the direction of the search.
                const from = if (forward) page else page -| (search_batch - 1);
                a.needText(from, if (forward) search_batch else page - from + 1);
            }
            const text = a.texts[page] orelse "";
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
                const found: usize = @intCast(b);
                if (a.mode == .text) {
                    if (found < a.top or found >= a.top + a.viewRows() or visited > 0) a.top = found -| a.viewRows() / 3;
                } else {
                    if (page != a.page) a.top = 0;
                    a.reveal = true;
                }
                a.page = page;
                a.match_line = found;
                a.left = 0;
                return;
            }
            page = if (forward) (page + 1) % d.page_count else (page + d.page_count - 1) % d.page_count;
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
            .fit_page => a.setMode(.page),
            .fit_width => a.setMode(.width),
            .as_text => a.setMode(.text),
            .info => if (a.doc) |d| a.message("Document", "{s}\n\npages:      {d}\nbookmarks:  {d}\n\npinfo(1) shows more.", .{ baseName(a.path()), d.page_count, d.bookmarks.len }),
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
            .escape => {
                a.marking = false;
                a.match_line = null;
            },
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
                'p' => a.act(.fit_page),
                'w' => a.act(.fit_width),
                't' => a.act(.as_text),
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
                if (n >= 1 and a.doc != null and n <= a.doc.?.page_count) a.goToPage(n - 1) else a.note("no such page: {s}", .{value});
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
        if (a.mode != .text) {
            if (a.pictureArea()) |r| {
                s.fill(r.x, r.y, r.cols, r.rows, ' ', .page);
            } else _ = s.text(2, 3, s.cols -| 4, "(this page cannot be drawn; press t for its text)", .text, 0);
            a.drawScrollBar(s);
            return;
        }
        a.needText(a.page, 1);
        const q: []const u8 = if (a.marking) a.query[0..a.query_len] else "";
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
        a.drawScrollBar(s);
    }

    fn drawScrollBar(a: *App, s: *Screen) void {
        const total = a.contentRows();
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
            std.fmt.bufPrint(&buf, "Page {d}/{d}  Line {d} ", .{ a.page + 1, d.page_count, a.top + 1 }) catch ""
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
    var text_only = false;
    var p = getopt.Parser.init(ctx, "t", &.{
        .{ .name = "text", .id = 't' },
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
            't' => text_only = true,
            else => unreachable,
        },
    };
    if (p.operands.items.len > 1) {
        getopt.usageError(ctx, "extra operand '{s}'", .{p.operands.items[1]});
        return 2;
    }
    if (password_file) |f| if (!password.fromFile(ctx, f)) return 2;

    // Pictures need Kitty graphics, and ordered replies (no multiplexer).
    var graphics = false;
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    if (!text_only and hints.multiplexer == .none and root.terminal.detect.passthroughFor(hints) == .none) {
        if (root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = 1000 })) |detected| {
            graphics = root.terminal.require.allowed(&detected, .kitty_graphics, .{});
        } else |e| if (e == error.Interrupted) return 130;
    }

    var session = Session.open(ctx.io) catch {
        cli.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    defer session.close();

    const app = ctx.gpa.create(App) catch return 4;
    defer ctx.gpa.destroy(app);
    app.* = .{ .ctx = ctx, .session = &session, .arena = .init(ctx.gpa) };
    defer app.arena.deinit();
    defer app.forgetPicture();
    var fonts: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer fonts.deinit();
    if (graphics) {
        const chosen = (transfer.choose(&session, ctx.gpa, .auto, cli.getenv(ctx, "SSH_CONNECTION") != null, true, 1000) catch |e|
            return if (e == error.Interrupted) 130 else 4) orelse .inline_data;
        app.method = transfer.orCompressed(&session, ctx.gpa, chosen, 1000) catch |e|
            return if (e == error.Interrupted) 130 else 4;
        app.mode = .page;
        document.raster.loadFonts(ctx.io, fonts.allocator());
        // An id of this run's own, so other pictures are left alone.
        app.image_id = 0x50_0000 + ((@as(u32, @intCast(std.os.linux.getpid())) & 0x7_ffff) << 1);
    }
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
    defer if (app.method != null) {
        var buf: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        kitty.writeDeleteImage(&w, app.image_id, true, .none) catch {};
        kitty.writeDeleteImage(&w, app.image_id ^ 1, true, .none) catch {};
        session.write(w.buffered()) catch {};
    };

    var dirty = true;
    var inbuf: [1024]u8 = undefined;
    while (!app.quit) {
        const term = size_mod.query(session.file);
        const cols: usize = if (term) |t| t.cols else 80;
        const rows: usize = if (term) |t| t.rows else 24;
        const cell_width = if (term) |t| t.cell_width else size_mod.default_cell_width;
        const cell_height = if (term) |t| t.cell_height else size_mod.default_cell_height;
        app.cell_known = if (term) |t| t.cell_known else false;
        if (cell_width != app.cell_width or cell_height != app.cell_height) {
            app.cell_width = cell_width;
            app.cell_height = cell_height;
            dirty = true;
        }
        if (cols != screen.cols or rows != screen.rows) {
            screen.resize(ctx.gpa, cols, rows) catch return 4;
            app.cols = cols;
            app.rows = rows;
            dirty = true;
        }
        if (dirty) {
            app.preparePicture();
            app.revealMatch();
            app.draw(&screen);
            out.clearRetainingCapacity();
            // Synchronized output (mode 2026), ignored where unknown.
            out.writer.writeAll("\x1b[?2026h") catch return 4;
            screen.write(&out.writer, colour) catch return 4;
            app.placePicture(&out.writer, &screen) catch return 4;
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
