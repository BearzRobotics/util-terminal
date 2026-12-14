// SPDX-License-Identifier: GPL-2.0-or-later
//! pview: read PDF documents in a full-screen interface in the manner of
//! MS-DOS Edit: a menu bar, drop-down menus, dialogs, mouse and keys. Pages are
//! shown as pictures where the terminal has Kitty graphics, else as text.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const document = root.media.document;
const match_marks = document.marks;
const notes = document.notes;
const words_mod = document.words;
const keys = root.tui.input;
const Screen = root.tui.screen.Screen;
const size_mod = root.terminal.size;
const Session = root.terminal.session.Session;
const kitty = root.protocol.kitty_graphics;
const renderer = root.protocol.renderer;
const transfer = root.terminal.transfer;
const kg = root.terminal.verify.kitty_graphics;
const flow = root.tui.flow;

const help_text =
    \\Usage: pview [OPTION]... [FILE]
    \\Read a PDF document in the terminal. Pages are shown as pictures if the
    \\terminal has Kitty graphics, otherwise as text.
    \\
    \\  -t, --text              show pages as text
    \\      --password-file=F   read the password from the first line of F
    \\                            (otherwise it is asked for)
    \\      --json-in           files from JSON records on stdin
    \\  -h, --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\F10 or Alt with a menu's first letter opens the menus; the mouse works too.
    \\F1 lists the keys. q or Ctrl-C quits.
    \\
    \\Exit status: 0 quit normally; 1 the file could not be opened; 2 usage
    \\error; 4 terminal I/O error.
    \\
    \\Examples:
    \\  pview manual.pdf
    \\
    \\See pview(1) in the manual (man pview).
    \\
;

const Action = enum { open, info, quit, fit_page, fit_width, as_text, bookmarks, find, find_next, find_previous, clear_search, continuous, next_page, previous_page, first_page, last_page, go_to, show_keys, about, highlight, add_note, list_notes, save_into_pdf, copy_path, print_path, rename_file, trash_file };
const Menus = root.tui.menu.Bar(Action);

/// The menus, with the state of the scrolling setting shown in its label.
fn menusFor(comptime continuous: []const u8) [6]Menus.Menu {
    return .{
        .{ .title = "File", .items = &.{
            .{ .label = "Open...", .hint = "Ctrl-O", .action = .open },
            .{ .label = "Document info...", .action = .info },
            .{ .label = "Copy path", .hint = "y", .action = .copy_path },
            .{ .label = "Print path and exit", .hint = "P", .action = .print_path },
            .{ .label = "Rename...", .hint = "F2", .action = .rename_file },
            .{ .label = "Move to trash...", .hint = "F8", .action = .trash_file },
            .{ .label = "Exit", .hint = "q", .action = .quit },
        } },
        .{ .title = "View", .items = &.{
            .{ .label = "Page", .hint = "p", .action = .fit_page },
            .{ .label = "Width", .hint = "w", .action = .fit_width },
            .{ .label = "Text", .hint = "t", .action = .as_text },
            .{ .label = continuous, .hint = "c", .action = .continuous },
            .{ .label = "Contents...", .hint = "b", .action = .bookmarks },
        } },
        .{ .title = "Search", .items = &.{
            .{ .label = "Find...", .hint = "Ctrl-F", .action = .find },
            .{ .label = "Next match", .hint = "n, F3", .action = .find_next },
            .{ .label = "Previous match", .hint = "N", .action = .find_previous },
            .{ .label = "End search", .hint = "Esc", .action = .clear_search },
        } },
        .{ .title = "Notes", .items = &.{
            .{ .label = "Highlight", .hint = "h", .action = .highlight },
            .{ .label = "Add note...", .hint = "a", .action = .add_note },
            .{ .label = "List...", .hint = "l", .action = .list_notes },
            .{ .label = "Save into the PDF...", .action = .save_into_pdf },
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
}

const menus_continuous = menusFor("[x] Continuous scrolling");
const menus_paged = menusFor("[ ] Continuous scrolling");

const key_help =
    \\F10, Alt-letter   menus
    \\Up, Down          scroll by a line
    \\PgUp, PgDn, space scroll by a screen
    \\Left, Right       scroll sideways
    \\[  ]              previous, next page
    \\Home, End         first, last page
    \\Ctrl-G            go to a page
    \\Ctrl-F or /       find        n, N  next, previous
    \\Esc               end the search
    \\p  w  t           whole page, page width, text
    \\c                 continuous scrolling on or off
    \\b                 contents
    \\h  a  l           highlight, note, list of notes
    \\  choosing:       arrows or hjkl, v select, V lines, x box, Enter
    \\y  P              copy the file's path; quit and print it
    \\F2  F8            rename; move to the trash
    \\Ctrl-O            open        q     quit
;

const Dialog = union(enum) {
    none,
    /// A line to type, for the purpose given.
    prompt: Purpose,
    /// Text to read; any key closes it.
    message: struct { title: []const u8, text: []const u8 },
    bookmarks,
    /// The list of highlights and notes.
    notes,
    /// Whether to write the notes into the PDF.
    confirm_save,

    const Purpose = enum { open, find, go_to, password, note };
};

const Mode = enum { page, width, text };

/// Pages whose text is read at once while searching.
const search_batch = 32;

/// Most blocks a picture is cut into; a menu or dialog needs at most four.
const max_blocks = 16;

/// Most pages on screen, and so held, at once.
const max_slots = 6;

/// What is being chosen on one page, to highlight or to note. On a drawn page
/// the cursor goes from word to word; shown as text, from line to line. Or a
/// box is put anywhere on a drawn page, whatever its text.
const Selection = struct {
    page: usize,
    cursor: usize = 0,
    /// The other end, once the choice is being stretched.
    anchor: ?usize = null,
    /// Whole lines, of words.
    linewise: bool = false,
    box: ?Box = null,
    /// What Enter does.
    intent: enum { highlight, note } = .highlight,
};

/// The box cursor, and where its other corner was put.
const Box = struct {
    at: notes.Rect,
    anchor: ?notes.Rect = null,

    fn area(b: Box) notes.Rect {
        const o = b.anchor orelse return b.at;
        return .{ .x0 = @min(o.x0, b.at.x0), .y0 = @min(o.y0, b.at.y0), .x1 = @max(o.x1, b.at.x1), .y1 = @max(o.y1, b.at.y1) };
    }

    /// Move by (dx, dy), keeping the size and staying on the page.
    fn move(b: *Box, dx: f32, dy: f32) void {
        const w = b.at.x1 - b.at.x0;
        const h = b.at.y1 - b.at.y0;
        const x = std.math.clamp(b.at.x0 + dx, 0, @max(0, 1 - w));
        const y = std.math.clamp(b.at.y0 + dy, 0, @max(0, 1 - h));
        b.at = .{ .x0 = x, .y0 = y, .x1 = @min(1, x + w), .y1 = @min(1, y + h) };
    }
};

/// A row of the list of notes.
const Entry = struct {
    mark: notes.Mark,
    /// Its index among our own marks; null for one that is in the PDF.
    own: ?usize,
};

/// What a drawn page was made for.
const Geometry = struct {
    mode: Mode,
    cols: usize,
    rows: usize,
    cell_width: u32,
    cell_height: u32,
};

/// One drawn page, and the picture of it the terminal holds. Each slot has a
/// pair of ids: a new picture goes under the other one while the old stays on
/// screen, so nothing flashes.
const Slot = struct {
    used: bool = false,
    page: usize = 0,
    geometry: Geometry = undefined,
    /// The page without marks; null if it cannot be drawn.
    drawn: ?document.raster.Picture = null,
    /// The places of the text searched for.
    spans: []match_marks.Span = &.{},
    spans_key: u64 = 0,
    /// Whether the terminal holds a picture, under `id`, and what is marked.
    held: bool = false,
    id: u32 = 0,
    marked: u64 = 0,
    line: ?usize = null,
    /// What highlights and cursor the terminal's picture shows.
    decor: u64 = 0,
    last_used: u64 = 0,
};

const App = struct {
    ctx: cli.Context,
    session: *Session,
    files: *root.files.actions.Actions,
    /// How pictures are sent; null when the terminal shows none.
    method: ?transfer.Method = null,
    mode: Mode = .text,
    cell_width: u32 = size_mod.default_cell_width,
    cell_height: u32 = size_mod.default_cell_height,
    cell_known: bool = false,
    /// The id of the picture held. A new one goes under the other id of the
    /// pair, while the old stays on screen, so a page turn does not flash.
    image_id: u32 = 2,
    slots: [max_slots]Slot = @splat(.{}),
    clock: u64 = 0,
    /// Pictures to take back from the terminal once the new ones are placed.
    stale: [max_slots * 2]u32 = undefined,
    stale_len: usize = 0,
    /// Whether pages follow each other when scrolling.
    continuous: bool = true,
    /// Whether the terminal's picture of each part on screen is ready.
    parts: [max_slots]flow.Part = undefined,
    parts_len: usize = 0,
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
    /// The file a failed or unfinished Open names, and the password tried for
    /// it. They replace `path_buf` and `password` only when it opens.
    cand_buf: [4096]u8 = undefined,
    cand_len: usize = 0,
    cand_password: [512]u8 = undefined,
    cand_password_len: usize = 0,

    page: usize = 0,
    top: usize = 0,
    left: usize = 0,

    bar: Menus = .{ .menus = &menus_continuous },
    dialog: Dialog = .none,
    field: [4096]u8 = undefined,
    field_len: usize = 0,
    chosen_mark: usize = 0,

    query: [256]u8 = undefined,
    query_len: usize = 0,
    /// The page and line of the current match.
    match_page: usize = 0,
    match_line: ?usize = null,
    /// Whether matches are marked on the page.
    marking: bool = false,
    /// Set to scroll the picture to the current match once it is drawn.
    reveal: bool = false,

    /// Highlights and notes kept beside the document; their strings are in
    /// `marks_arena`.
    marks: std.ArrayList(notes.Mark) = .empty,
    marks_arena: std.heap.ArenaAllocator,
    /// Set when the notes file holds something we would lose by writing it.
    notes_locked: bool = false,
    /// Counts changes of the marks, so pictures are repainted.
    revision: u64 = 0,
    /// By page, once asked for: the marks in the PDF, and the lines.
    in_pdf: []?[]const notes.Mark = &.{},
    line_cache: []?[]const notes.Line = &.{},
    word_cache: []?[]const words_mod.Word = &.{},
    select: ?Selection = null,
    /// Where the mouse button went down, on a line of a page.
    pressed: ?Selection = null,
    /// A mark waiting for its note to be typed, or the one being edited.
    pending: ?notes.Mark = null,
    editing: ?usize = null,
    list_arena: std.heap.ArenaAllocator,
    list: []const Entry = &.{},
    chosen_note: usize = 0,

    message_buf: [512]u8 = undefined,
    /// The first line shown of a message taller than the screen.
    message_top: usize = 0,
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
        a.message_top = 0;
        a.dialog = .{ .message = .{ .title = title, .text = s } };
    }

    // ---- the document ----

    /// Open `name` with `password`. On failure the document shown before
    /// stays, under its own name and password.
    fn open(a: *App, name: []const u8, password: []const u8) void {
        if (name.len == 0 or name.len > a.cand_buf.len or password.len > a.cand_password.len) return;
        std.mem.copyForwards(u8, &a.cand_buf, name);
        a.cand_len = name.len;
        std.mem.copyForwards(u8, &a.cand_password, password);
        a.cand_password_len = password.len;
        a.load(a.cand_buf[0..a.cand_len], a.cand_password[0..a.cand_password_len]);
    }

    /// Read the shown document again (its file has changed).
    fn reload(a: *App) void {
        a.open(a.path(), a.password.get());
    }

    fn load(a: *App, name: []const u8, password: []const u8) void {
        const gpa = a.ctx.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const bytes = Io.Dir.cwd().readFileAlloc(a.ctx.io, name, arena.allocator(), .limited(document.input.max_bytes)) catch |e| {
            arena.deinit();
            return a.message("Open", "{s}\n{s}", .{ baseName(name), if (e == error.FileNotFound) "no such file" else "cannot be read" });
        };
        const outcome = document.pages.load(gpa, arena.allocator(), bytes, password) catch {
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
                const in_pdf = arena.allocator().alloc(?[]const notes.Mark, d.page_count) catch {
                    arena.deinit();
                    return a.message("Open", "out of memory", .{});
                };
                @memset(in_pdf, null);
                const line_cache = arena.allocator().alloc(?[]const notes.Line, d.page_count) catch {
                    arena.deinit();
                    return a.message("Open", "out of memory", .{});
                };
                @memset(line_cache, null);
                const word_cache = arena.allocator().alloc(?[]const words_mod.Word, d.page_count) catch {
                    arena.deinit();
                    return a.message("Open", "out of memory", .{});
                };
                @memset(word_cache, null);
                a.arena.deinit();
                // Now the candidate is the document: its name and password.
                std.mem.copyForwards(u8, &a.path_buf, name);
                a.path_len = name.len;
                std.mem.copyForwards(u8, &a.password.buf, password);
                a.password.text = a.password.buf[0..password.len];
                a.in_pdf = in_pdf;
                a.line_cache = line_cache;
                a.word_cache = word_cache;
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
                a.select = null;
                a.pressed = null;
                a.loadNotes();
            },
            .needs_password => {
                arena.deinit();
                if (password.len > 0) a.note("that password does not open it", .{});
                a.field_len = 0;
                a.dialog = .{ .prompt = .password };
            },
            .failed => |why| {
                arena.deinit();
                a.message("Open", "{s}\n{s}", .{ baseName(name), why });
            },
        }
    }

    /// A page's text, if `needText` has read it.
    fn pageText(a: *const App, page: usize) []const u8 {
        return if (page < a.texts.len) a.texts[page] orelse "" else "";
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

    /// Rows that show the pages.
    fn viewRows(a: *const App) usize {
        return a.rows -| 3;
    }

    fn pageCount(a: *const App) usize {
        return if (a.doc) |d| d.page_count else 0;
    }

    /// Lines of a page as text, or rows its picture takes; at least 1.
    fn pageRows(a: *App, page: usize) usize {
        if (a.mode == .text) {
            a.needText(page, 1);
            return lineCount(a.pageText(page));
        }
        const slot = a.slotFor(page);
        const picture = slot.drawn orelse return 1;
        return @max(1, (picture.height + a.cell_height - 1) / a.cell_height);
    }

    /// What `flow` asks of the document.
    const Pages = struct {
        app: *App,
        pub fn count(p: Pages) usize {
            return p.app.pageCount();
        }
        pub fn rows(p: Pages, page: usize) usize {
            return p.app.pageRows(page);
        }
    };

    fn pages(a: *App) Pages {
        return .{ .app = a };
    }

    fn position(a: *const App) flow.Position {
        return .{ .page = a.page, .top = a.top };
    }

    fn moveTo(a: *App, at: flow.Position) void {
        a.page = at.page;
        a.top = at.top;
    }

    // ---- highlights and notes ----

    fn notesPath(a: *const App, buf: []u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}" ++ notes.file_suffix, .{a.path()}) catch null;
    }

    fn loadNotes(a: *App) void {
        a.marks.clearRetainingCapacity();
        _ = a.marks_arena.reset(.free_all);
        a.notes_locked = false;
        a.pending = null;
        a.editing = null;
        a.revision += 1;
        var buf: [4200]u8 = undefined;
        const file = a.notesPath(&buf) orelse return;
        const arena = a.marks_arena.allocator();
        const data = Io.Dir.cwd().readFileAlloc(a.ctx.io, file, arena, .limited(notes.max_file)) catch |e| {
            if (e == error.FileNotFound) return;
            a.notes_locked = true;
            return a.message("Notes", "{s}\ncannot be read; notes will not be saved.", .{baseName(file)});
        };
        var skipped: usize = 0;
        const found = notes.parse(arena, data, &skipped) catch {
            a.notes_locked = true;
            return a.message("Notes", "{s}\nis not a notes file; notes will not be saved.", .{baseName(file)});
        };
        a.marks.appendSlice(a.ctx.gpa, found) catch {
            a.notes_locked = true;
            return;
        };
        if (skipped > 0) {
            a.notes_locked = true;
            a.message("Notes", "{s}\nhas {d} lines that cannot be understood.\nSo that they are not lost, changes will not be saved.", .{ baseName(file), skipped });
        }
    }

    /// Write the notes file, or remove it when there is nothing to keep.
    fn saveNotes(a: *App) bool {
        a.revision += 1;
        var buf: [4200]u8 = undefined;
        const file = a.notesPath(&buf) orelse return false;
        if (a.notes_locked) {
            a.note("not saved: see the message about the notes file", .{});
            return false;
        }
        a.writeNotes(file) catch {
            a.message("Notes", "{s}\ncannot be written. The notes are kept only\nuntil pview is closed.", .{baseName(file)});
            return false;
        };
        return true;
    }

    fn writeNotes(a: *App, file: []const u8) !void {
        const cwd = Io.Dir.cwd();
        if (a.marks.items.len == 0) {
            cwd.deleteFile(a.ctx.io, file) catch |e| if (e != error.FileNotFound) return e;
            return;
        }
        var out: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer out.deinit();
        try notes.write(&out.writer, a.marks.items);
        // A link is followed (the file it names is the one kept up to date); an
        // existing file keeps its mode, a new one takes the document's.
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const target = if (cwd.realPathFile(a.ctx.io, file, &real_buf)) |n| real_buf[0..n] else |_| file;
        const permissions: Io.File.Permissions = if (cwd.statFile(a.ctx.io, target, .{})) |st|
            st.permissions
        else |_| if (cwd.statFile(a.ctx.io, a.path(), .{})) |st| st.permissions else |_| .default_file;
        var atomic = try cwd.createFileAtomic(a.ctx.io, target, .{ .replace = true });
        defer atomic.deinit(a.ctx.io);
        try atomic.file.writeStreamingAll(a.ctx.io, out.written());
        try atomic.file.setPermissions(a.ctx.io, permissions);
        try atomic.replace(a.ctx.io);
    }

    fn linesOf(a: *App, page: usize) []const notes.Line {
        if (page >= a.line_cache.len) return &.{};
        if (a.line_cache[page]) |l| return l;
        const l = notes.pageLines(a.ctx.gpa, a.arena.allocator(), a.bytes, a.password.get(), page) catch return &.{};
        a.line_cache[page] = l;
        return l;
    }

    fn wordsOf(a: *App, page: usize) []const words_mod.Word {
        if (page >= a.word_cache.len) return &.{};
        if (a.word_cache[page]) |w| return w;
        const w = words_mod.pageWords(a.ctx.gpa, a.arena.allocator(), a.bytes, a.password.get(), page) catch return &.{};
        a.word_cache[page] = w;
        return w;
    }

    /// The first and last of what is chosen.
    fn chosenSpan(a: *App, sel: Selection) [2]usize {
        const other = sel.anchor orelse sel.cursor;
        var span = [2]usize{ @min(other, sel.cursor), @max(other, sel.cursor) };
        if (sel.linewise and a.mode != .text) {
            const words = a.wordsOf(sel.page);
            if (span[1] < words.len) span = .{ words_mod.lineStart(words, span[0]), words_mod.lineEnd(words, span[1]) };
        }
        return span;
    }

    /// The places of what is chosen, one for each line, and its text.
    fn chosen(a: *App, sel: Selection, arena: std.mem.Allocator, rects: *std.ArrayList(notes.Rect), quote: *std.ArrayList(u8)) !void {
        if (sel.box) |b| return rects.append(arena, b.area());
        const span = a.chosenSpan(sel);
        if (a.mode == .text) {
            const lines = a.linesOf(sel.page);
            for (span[0]..span[1] + 1) |i| {
                if (i >= lines.len or rects.items.len == notes.max_rects) break;
                const r = lines[i].rect orelse continue;
                try rects.append(arena, r);
                if (quote.items.len + lines[i].text.len < notes.max_text) {
                    if (quote.items.len > 0) try quote.append(arena, ' ');
                    try quote.appendSlice(arena, lines[i].text);
                }
            }
            return;
        }
        const words = a.wordsOf(sel.page);
        var line: ?u32 = null;
        for (span[0]..span[1] + 1) |i| {
            if (i >= words.len) break;
            const word = words[i];
            if (line == word.line) {
                const r = &rects.items[rects.items.len - 1];
                r.* = .{ .x0 = @min(r.x0, word.rect.x0), .y0 = @min(r.y0, word.rect.y0), .x1 = @max(r.x1, word.rect.x1), .y1 = @max(r.y1, word.rect.y1) };
            } else {
                if (rects.items.len == notes.max_rects) break;
                try rects.append(arena, word.rect);
                line = word.line;
            }
            if (quote.items.len + word.text.len < notes.max_text) {
                if (quote.items.len > 0) try quote.append(arena, ' ');
                try quote.appendSlice(arena, word.text);
            }
        }
    }

    fn marksInPdf(a: *App, page: usize) []const notes.Mark {
        if (page >= a.in_pdf.len) return &.{};
        if (a.in_pdf[page]) |m| return m;
        const m = notes.inDocument(a.ctx.gpa, a.arena.allocator(), a.bytes, a.password.get(), page, 1) catch return &.{};
        a.in_pdf[page] = m;
        return m;
    }

    /// Changes whenever the highlights or cursor of `page` do.
    fn decorKey(a: *const App, page: usize) u64 {
        var h = std.hash.Wyhash.init(a.revision);
        if (a.select) |sel| if (sel.page == page) {
            h.update(std.mem.asBytes(&sel.cursor));
            const anchor = sel.anchor orelse sel.cursor;
            h.update(std.mem.asBytes(&anchor));
            h.update(&.{@intFromBool(sel.linewise)});
            if (sel.box) |b| h.update(std.mem.asBytes(&b.area()));
        };
        return h.final();
    }

    fn hasDecor(a: *App, page: usize) bool {
        for (a.marks.items) |m| if (m.page == page) return true;
        if (a.select) |sel| if (sel.page == page) return true;
        return a.marksInPdf(page).len > 0;
    }

    fn paintDecor(a: *App, rgba: []u8, width: u32, height: u32, page: usize) void {
        const corner = [_]notes.Rect{.{ .x0 = 0.03, .y0 = 0.02, .x1 = 0.06, .y1 = 0.04 }};
        // Annotations in the PDF are part of the drawn page: only point out
        // those that carry a note.
        for (a.marksInPdf(page)) |m| {
            if (m.page != page or m.note.len == 0) continue;
            notes.paint(rgba, width, height, if (m.rects.len > 0) m.rects else &corner, .tab);
        }
        for (a.marks.items) |m| {
            if (m.page != page) continue;
            const look: notes.Look = if (m.note.len > 0) .noted else .marked;
            notes.paint(rgba, width, height, if (m.rects.len > 0) m.rects else &corner, look);
        }
        const sel = a.select orelse return;
        if (sel.page != page) return;
        var arena: std.heap.ArenaAllocator = .init(a.ctx.gpa);
        defer arena.deinit();
        var rects: std.ArrayList(notes.Rect) = .empty;
        var quote: std.ArrayList(u8) = .empty;
        a.chosen(sel, arena.allocator(), &rects, &quote) catch return;
        notes.paint(rgba, width, height, rects.items, .cursor);
    }

    /// The rows of its page that a place takes.
    fn rowsOfRect(a: *App, page: usize, r: notes.Rect) [2]usize {
        const picture = a.slotFor(page).drawn orelse return .{ 0, 0 };
        const h: f32 = @floatFromInt(picture.height);
        const y0: usize = @intFromFloat(r.y0 * h);
        const y1: usize = @intFromFloat(r.y1 * h);
        return .{ y0 / a.cell_height, (y1 -| 1) / a.cell_height };
    }

    /// The rows of its page that line `i` takes.
    fn rowsOfLine(a: *App, page: usize, i: usize) [2]usize {
        if (a.mode == .text) return .{ i, i };
        const lines = a.linesOf(page);
        if (i >= lines.len) return .{ 0, 0 };
        return a.rowsOfRect(page, lines[i].rect orelse return .{ 0, 0 });
    }

    /// Bring what the cursor is on into view.
    fn showCursor(a: *App) void {
        const sel = a.select orelse return;
        const rows = if (sel.box) |b| a.rowsOfRect(sel.page, b.at) else if (a.mode == .text) .{ sel.cursor, sel.cursor } else blk: {
            const words = a.wordsOf(sel.page);
            if (sel.cursor >= words.len) return;
            break :blk a.rowsOfRect(sel.page, words[sel.cursor].rect);
        };
        a.ensureVisible(sel.page, rows[0], rows[1]);
    }

    /// Scroll, if need be, so that rows `first` to `last` of `page` show.
    fn ensureVisible(a: *App, page: usize, first: usize, last: usize) void {
        var buf: [max_slots]flow.Part = undefined;
        for (flow.layout(a.pages(), a.position(), a.viewRows(), a.continuous, &buf)) |part| {
            if (part.page == page and first >= part.first and last < part.first + part.rows) return;
        }
        a.page = page;
        a.top = first -| a.viewRows() / 3;
        if (!a.continuous) a.top = @min(a.top, a.pageRows(a.page) -| a.viewRows());
    }

    /// The first line with something on it, from `from` in the direction given.
    fn lineFrom(a: *App, page: usize, from: usize, forward: bool) ?usize {
        const lines = a.linesOf(page);
        var i = from;
        while (i < lines.len) {
            if (lines[i].rect != null) return i;
            if (forward) i += 1 else {
                if (i == 0) break;
                i -= 1;
            }
        }
        return null;
    }

    /// Highlight, or note: the current match of a search, else choose.
    fn beginMark(a: *App, with_note: bool) void {
        if (a.doc == null or a.pageCount() == 0) return;
        if (a.select != null) return a.finishSelection(with_note);
        if (a.marking and a.match_line != null) return a.markMatch(with_note);
        var sel: Selection = .{ .page = a.pageInView(), .intent = if (with_note) .note else .highlight };
        // The first line or word on screen.
        for (a.parts[0..a.parts_len]) |part| {
            sel.page = part.page;
            if (a.mode == .text) {
                for (a.linesOf(part.page), 0..) |l, i| {
                    if (l.rect == null or i < part.first or i >= part.first + part.rows) continue;
                    sel.cursor = i;
                    a.select = sel;
                    return;
                }
            } else for (a.wordsOf(part.page), 0..) |word, i| {
                const rows = a.rowsOfRect(part.page, word.rect);
                if (rows[0] < part.first or rows[1] >= part.first + part.rows) continue;
                sel.cursor = i;
                a.select = sel;
                return;
            }
        }
        if (with_note) return a.askNote(.{ .page = @intCast(a.pageInView()), .rects = &.{} });
        // No text to go by: a box can still be put anywhere on a picture.
        if (a.mode == .text) return a.note("no text to highlight here", .{});
        sel.page = a.pageInView();
        sel.box = a.newBox(sel);
        a.select = sel;
    }

    /// A box two cells wide and one high: where the word cursor is, else in
    /// the middle of what shows.
    fn newBox(a: *App, sel: Selection) ?Box {
        const picture = a.slotFor(sel.page).drawn orelse return null;
        const w = @as(f32, @floatFromInt(2 * a.cell_width)) / @as(f32, @floatFromInt(picture.width));
        const h = @as(f32, @floatFromInt(a.cell_height)) / @as(f32, @floatFromInt(picture.height));
        var x: f32 = 0.5;
        var y: f32 = 0.5;
        for (a.parts[0..a.parts_len]) |part| if (part.page == sel.page) {
            y = (@as(f32, @floatFromInt(part.first)) + @as(f32, @floatFromInt(part.rows)) / 2) * h;
        };
        const words = a.wordsOf(sel.page);
        if (sel.cursor < words.len) {
            x = words[sel.cursor].rect.x0;
            y = words[sel.cursor].rect.y0;
        }
        var box: Box = .{ .at = .{ .x0 = 0, .y0 = 0, .x1 = @min(w, 1), .y1 = @min(h, 1) } };
        box.move(x, y);
        return box;
    }

    fn markMatch(a: *App, with_note: bool) void {
        const gpa = a.ctx.gpa;
        const line = a.match_line.?;
        const spans = match_marks.locate(gpa, a.bytes, a.password.get(), a.match_page, a.query[0..a.query_len]) catch return;
        defer gpa.free(spans);
        const arena = a.marks_arena.allocator();
        var rects: std.ArrayList(notes.Rect) = .empty;
        for (spans) |sp| {
            if (sp.line != line or rects.items.len == notes.max_rects) continue;
            rects.append(arena, .{ .x0 = sp.x0, .y0 = sp.y0, .x1 = sp.x1, .y1 = sp.y1 }) catch return;
        }
        if (rects.items.len == 0) return a.note("the match has no place on the page", .{});
        const quote = arena.dupe(u8, a.query[0..a.query_len]) catch return;
        const mark: notes.Mark = .{ .page = @intCast(a.match_page), .rects = rects.items, .quote = quote };
        if (with_note) a.askNote(mark) else a.addMark(mark);
    }

    fn finishSelection(a: *App, with_note: bool) void {
        const sel = a.select orelse return;
        a.select = null;
        const arena = a.marks_arena.allocator();
        var rects: std.ArrayList(notes.Rect) = .empty;
        var quote: std.ArrayList(u8) = .empty;
        a.chosen(sel, arena, &rects, &quote) catch return;
        if (rects.items.len == 0) return;
        const mark: notes.Mark = .{ .page = @intCast(sel.page), .rects = rects.items, .quote = quote.items };
        if (with_note) a.askNote(mark) else a.addMark(mark);
    }

    fn askNote(a: *App, mark: notes.Mark) void {
        a.pending = mark;
        a.editing = null;
        a.startPrompt(.note);
    }

    fn addMark(a: *App, mark: notes.Mark) void {
        if (a.marks.items.len >= notes.max_marks) return a.note("no room for more notes", .{});
        a.marks.append(a.ctx.gpa, mark) catch return;
        if (a.saveNotes()) a.note("{s} on page {d}", .{ if (mark.note.len > 0) "noted" else "highlighted", mark.page + 1 });
    }

    /// Keys while choosing, much as in a terminal's copy mode.
    fn selectionKey(a: *App, key: keys.Key) bool {
        const sel = &(a.select orelse return false);
        const Way = enum { left, right, up, down, start, end };
        var far: f32 = 1;
        const way: Way = switch (key) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
            .home => .start,
            .end => .end,
            .enter => {
                a.finishSelection(sel.intent == .note);
                return true;
            },
            .escape => {
                a.select = null;
                return true;
            },
            .char => |c| blk: {
                if (c == 'H' or c == 'J' or c == 'K' or c == 'L') far = 5;
                switch (c) {
                    'h', 'b', 'H' => break :blk .left,
                    'l', 'w', 'L' => break :blk .right,
                    'k', 'K' => break :blk .up,
                    'j', 'J' => break :blk .down,
                    '0' => break :blk .start,
                    '$' => break :blk .end,
                    'y' => a.finishSelection(sel.intent == .note),
                    'a' => a.finishSelection(true),
                    'q' => a.select = null,
                    'v', ' ' => if (sel.box) |*b| {
                        b.anchor = if (b.anchor == null) b.at else null;
                    } else {
                        sel.anchor = if (sel.anchor == null) sel.cursor else null;
                        sel.linewise = false;
                    },
                    'V' => if (sel.box == null) {
                        sel.linewise = !sel.linewise;
                        sel.anchor = if (sel.linewise) sel.anchor orelse sel.cursor else null;
                    },
                    'x' => if (a.mode == .text) {
                        a.note("a box needs the page as a picture (p or w)", .{});
                    } else if (sel.box == null) {
                        sel.box = a.newBox(sel.*);
                        sel.anchor = null;
                        a.showCursor();
                    } else if (a.wordsOf(sel.page).len > 0) {
                        sel.box = null;
                        a.showCursor();
                    },
                    else => {},
                }
                return true;
            },
            else => return false,
        };

        if (sel.box) |*b| {
            const picture = a.slotFor(sel.page).drawn orelse return true;
            const dx = far * @as(f32, @floatFromInt(a.cell_width)) / @as(f32, @floatFromInt(picture.width));
            const dy = far * @as(f32, @floatFromInt(a.cell_height)) / @as(f32, @floatFromInt(picture.height));
            switch (way) {
                .left => b.move(-dx, 0),
                .right => b.move(dx, 0),
                .up => b.move(0, -dy),
                .down => b.move(0, dy),
                .start => b.move(-1, 0),
                .end => b.move(1, 0),
            }
            a.showCursor();
            return true;
        }

        const text = a.mode == .text;
        const words = if (text) &.{} else a.wordsOf(sel.page);
        const next: ?usize = switch (way) {
            .up, .down => if (text)
                (if (way == .down) a.lineFrom(sel.page, sel.cursor + 1, true) else if (sel.cursor > 0) a.lineFrom(sel.page, sel.cursor - 1, false) else null)
            else if (sel.cursor < words.len)
                words_mod.vertical(words, sel.cursor, way == .down, (words[sel.cursor].rect.x0 + words[sel.cursor].rect.x1) / 2)
            else
                null,
            .left => if (!text and sel.cursor > 0) sel.cursor - 1 else null,
            .right => if (!text and sel.cursor + 1 < words.len) sel.cursor + 1 else null,
            .start => if (!text and sel.cursor < words.len) words_mod.lineStart(words, sel.cursor) else null,
            .end => if (!text and sel.cursor < words.len) words_mod.lineEnd(words, sel.cursor) else null,
        };
        if (next) |i| {
            sel.cursor = i;
        } else if (sel.anchor == null and way != .start and way != .end) {
            // On to the neighbouring page; a mark stays on one page.
            const down = way == .down or way == .right;
            if (down and sel.page + 1 < a.pageCount()) {
                const first = if (text) a.lineFrom(sel.page + 1, 0, true) else if (a.wordsOf(sel.page + 1).len > 0) @as(?usize, 0) else null;
                if (first) |i| sel.* = .{ .page = sel.page + 1, .cursor = i, .intent = sel.intent };
            } else if (!down and sel.page > 0) {
                const count = if (text) a.linesOf(sel.page - 1).len else a.wordsOf(sel.page - 1).len;
                if (count > 0) {
                    const last = if (text) a.lineFrom(sel.page - 1, count - 1, false) else count - 1;
                    if (last) |i| sel.* = .{ .page = sel.page - 1, .cursor = i, .intent = sel.intent };
                }
            }
        }
        a.showCursor();
        return true;
    }

    /// The line of text under a cell of the screen.
    fn lineAt(a: *App, x: usize, y: usize) ?Selection {
        if (y < 2) return null;
        for (a.parts[0..a.parts_len]) |part| {
            if (y - 2 < part.y or y - 2 >= part.y + part.rows) continue;
            const row = part.first + (y - 2 - part.y);
            const lines = a.linesOf(part.page);
            if (a.mode == .text) {
                return if (row < lines.len and lines[row].rect != null) .{ .page = part.page, .cursor = row } else null;
            }
            const area = a.pictureArea(part) orelse return null;
            const picture = a.slotFor(part.page).drawn orelse return null;
            // The middle of the cell, as fractions of the page.
            const fx = (@as(f32, @floatFromInt(x -| area.x)) + 0.5) * @as(f32, @floatFromInt(a.cell_width)) / @as(f32, @floatFromInt(picture.width));
            const fy = (@as(f32, @floatFromInt(row)) + 0.5) * @as(f32, @floatFromInt(a.cell_height)) / @as(f32, @floatFromInt(picture.height));
            const reach = @as(f32, @floatFromInt(a.cell_height)) / @as(f32, @floatFromInt(picture.height));
            if (a.mode != .text) {
                const i = words_mod.nearest(a.wordsOf(part.page), fx, fy, reach) orelse return null;
                return .{ .page = part.page, .cursor = i };
            }
            var best: ?usize = null;
            var least: f32 = std.math.floatMax(f32);
            for (lines, 0..) |l, i| {
                const r = l.rect orelse continue;
                const dy = @max(0, r.y0 - fy, fy - r.y1);
                if (dy > reach) continue;
                // Sideways distance decides between columns.
                const distance = dy * 4 + @max(0, r.x0 - fx, fx - r.x1);
                if (distance < least) {
                    least = distance;
                    best = i;
                }
            }
            return if (best) |i| .{ .page = part.page, .cursor = i } else null;
        }
        return null;
    }

    /// Dragging over lines chooses them.
    fn drag(a: *App, x: usize, y: usize, released: bool) void {
        const here = a.lineAt(x, y);
        if (!released) {
            a.pressed = here;
            // A click moves the cursor of a choice already begun.
            if (a.select != null) if (here) |h| {
                a.select = .{ .page = h.page, .cursor = h.cursor, .intent = a.select.?.intent };
            };
            return;
        }
        const from = a.pressed orelse return;
        a.pressed = null;
        const to = here orelse return;
        if (from.page != to.page or from.cursor == to.cursor) return;
        const intent = if (a.select) |sel| sel.intent else .highlight;
        a.select = .{ .page = to.page, .cursor = to.cursor, .anchor = from.cursor, .intent = intent };
    }

    fn openNotes(a: *App) void {
        if (a.doc == null) return;
        // Deleting the last note comes here with the list open: it closes.
        a.dialog = .none;
        _ = a.list_arena.reset(.free_all);
        const arena = a.list_arena.allocator();
        a.list = &.{};
        var list: std.ArrayList(Entry) = .empty;
        a.busy("Reading notes...");
        const theirs = notes.inDocument(a.ctx.gpa, arena, a.bytes, a.password.get(), 0, a.pageCount()) catch &.{};
        for (a.marks.items, 0..) |m, i| list.append(arena, .{ .mark = m, .own = i }) catch return;
        for (theirs) |m| list.append(arena, .{ .mark = m, .own = null }) catch return;
        if (list.items.len == 0) return a.note("no highlights or notes yet: h highlights, a notes", .{});
        std.mem.sort(Entry, list.items, {}, struct {
            fn before(_: void, x: Entry, y: Entry) bool {
                if (x.mark.page != y.mark.page) return x.mark.page < y.mark.page;
                const xy: f32 = if (x.mark.rects.len > 0) x.mark.rects[0].y0 else 0;
                const yy: f32 = if (y.mark.rects.len > 0) y.mark.rects[0].y0 else 0;
                return xy < yy;
            }
        }.before);
        a.list = list.items;
        a.chosen_note = 0;
        a.dialog = .notes;
    }

    fn notesKey(a: *App, key: keys.Key) void {
        const d = a.notesBox();
        const visible = d.h -| 3;
        const last = a.list.len - 1;
        switch (key) {
            .escape => a.dialog = .none,
            .up => a.chosen_note -|= 1,
            .down => a.chosen_note = @min(a.chosen_note + 1, last),
            .page_up => a.chosen_note -|= visible,
            .page_down => a.chosen_note = @min(a.chosen_note + visible, last),
            .home => a.chosen_note = 0,
            .end => a.chosen_note = last,
            .enter => a.showNote(a.chosen_note),
            .delete => a.removeNote(a.chosen_note),
            .char => |c| switch (c) {
                'j' => a.chosen_note = @min(a.chosen_note + 1, last),
                'k' => a.chosen_note -|= 1,
                'd' => a.removeNote(a.chosen_note),
                'e' => a.editNote(a.chosen_note),
                'q' => a.dialog = .none,
                else => {},
            },
            .mouse => |m| switch (m.kind) {
                .wheel_up => a.chosen_note -|= 1,
                .wheel_down => a.chosen_note = @min(a.chosen_note + 1, last),
                .press => {
                    const inside = m.x > d.x and m.x + 1 < d.x + d.w and m.y > d.y and m.y + 2 < d.y + d.h;
                    if (!inside) {
                        a.dialog = .none;
                        return;
                    }
                    const i = a.chosen_note -| (visible -| 1) + (m.y - d.y - 1);
                    if (i <= last) a.showNote(i);
                },
                else => {},
            },
            else => {},
        }
    }

    /// Go to a mark, and show its note.
    fn showNote(a: *App, i: usize) void {
        const m = a.list[i].mark;
        a.goToPage(m.page);
        a.dialog = .none;
        if (m.rects.len > 0 and a.mode != .text) {
            if (a.slotFor(a.page).drawn) |picture| {
                const y: usize = @intFromFloat(m.rects[0].y0 * @as(f32, @floatFromInt(picture.height)));
                a.top = (y / a.cell_height) -| a.viewRows() / 3;
            }
        }
        if (m.note.len > 0) {
            a.message_top = 0;
            a.dialog = .{ .message = .{ .title = "Note", .text = m.note } };
        }
    }

    fn removeNote(a: *App, i: usize) void {
        const own = a.list[i].own orelse return a.note("that one is in the PDF; pview does not remove it", .{});
        _ = a.marks.orderedRemove(own);
        _ = a.saveNotes();
        const at = i;
        a.openNotes();
        if (a.dialog == .notes) a.chosen_note = @min(at, a.list.len - 1) else if (a.list.len == 0) a.dialog = .none;
    }

    fn editNote(a: *App, i: usize) void {
        const own = a.list[i].own orelse return a.note("that one is in the PDF; pview does not change it", .{});
        a.editing = own;
        a.pending = null;
        a.startPrompt(.note);
        const old = a.marks.items[own].note;
        const n = @min(old.len, a.field.len);
        @memcpy(a.field[0..n], old[0..n]);
        for (a.field[0..n]) |*c| if (c.* == '\n') {
            c.* = ' ';
        };
        a.field_len = n;
    }

    fn noteTyped(a: *App, value: []const u8) void {
        const text = a.marks_arena.allocator().dupe(u8, value[0..@min(value.len, notes.max_text)]) catch return;
        if (a.editing) |i| {
            a.editing = null;
            if (i < a.marks.items.len) {
                a.marks.items[i].note = text;
                _ = a.saveNotes();
            }
            return;
        }
        var mark = a.pending orelse return;
        a.pending = null;
        // A note on a page with nothing marked needs its words.
        if (text.len == 0 and mark.rects.len == 0) return;
        mark.note = text;
        a.addMark(mark);
    }

    fn askSave(a: *App) void {
        if (a.doc == null) return;
        if (a.marks.items.len == 0) return a.note("there are no notes of yours to save into the PDF", .{});
        if (a.notes_locked) return a.message("Save", "The notes file has lines pview does not understand,\nso it cannot be emptied after saving. Fix or remove\nthose lines first.", .{});
        a.dialog = .confirm_save;
    }

    /// Write our marks into the document as annotations. The file keeps its
    /// bytes and gains them at its end; they then leave the notes file.
    fn saveIntoPdf(a: *App) void {
        a.dialog = .none;
        const gpa = a.ctx.gpa;
        const io = a.ctx.io;
        const cwd = Io.Dir.cwd();
        // Through a symbolic link, the file it names is the one to change.
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const real = real_buf[0 .. cwd.realPathFile(io, a.path(), &real_buf) catch return a.message("Save", "the file is no longer there", .{})];
        const stat = cwd.statFile(io, real, .{}) catch return a.message("Save", "the file is no longer there", .{});
        const now = cwd.readFileAlloc(io, real, gpa, .limited(document.input.max_bytes)) catch return a.message("Save", "the file cannot be read", .{});
        const same = std.mem.eql(u8, now, a.bytes);
        gpa.free(now);
        if (!same) return a.message("Save", "The file has changed since it was opened.\nOpen it again first.", .{});
        a.busy("Saving...");
        const saved = notes.addition(gpa, a.bytes, a.password.get(), a.marks.items) catch return a.message("Save", "out of memory", .{});
        const added = switch (saved) {
            .addition => |bytes| bytes,
            .cannot_update => return a.message("Save", "This PDF cannot be added to (it is encrypted\nor damaged). Your notes stay in the notes file.", .{}),
            .failed => return a.message("Save", "The notes could not be written into this PDF.\nThey stay in the notes file.", .{}),
        };
        defer gpa.free(added);
        replaceFile(io, real, stat.permissions, a.bytes, added) catch
            return a.message("Save", "The PDF cannot be written.\nYour notes stay in the notes file.", .{});
        const count = a.marks.items.len;
        a.marks.clearRetainingCapacity();
        _ = a.saveNotes();
        const page = a.page;
        const top = a.top;
        a.reload();
        a.page = page;
        a.top = top;
        a.note("{d} saved into the PDF", .{count});
    }

    // ---- the pictures ----

    fn discard(a: *App, slot: *Slot) void {
        if (slot.drawn) |d| d.deinit(a.ctx.gpa);
        a.ctx.gpa.free(slot.spans);
        if (slot.held and a.stale_len < a.stale.len) {
            a.stale[a.stale_len] = slot.id;
            a.stale_len += 1;
        }
        slot.* = .{ .id = slot.id };
    }

    fn forgetPicture(a: *App) void {
        for (&a.slots) |*slot| a.discard(slot);
        a.parts_len = 0;
    }

    fn geometry(a: *const App) Geometry {
        return .{ .mode = a.mode, .cols = a.cols, .rows = a.rows, .cell_width = a.cell_width, .cell_height = a.cell_height };
    }

    /// The slot holding `page` as it is to be shown now, drawing it if need
    /// be in place of the one used longest ago.
    fn slotFor(a: *App, page: usize) *Slot {
        const want = a.geometry();
        a.clock += 1;
        var oldest = &a.slots[0];
        for (&a.slots) |*slot| {
            if (slot.used and slot.page == page and std.meta.eql(slot.geometry, want)) {
                slot.last_used = a.clock;
                return slot;
            }
            if (slot.last_used < oldest.last_used) oldest = slot;
        }
        a.discard(oldest);
        const area_width: u32 = @intCast((a.cols -| 2) * a.cell_width);
        const area_height: u32 = @intCast(a.viewRows() * a.cell_height);
        const bounds: document.raster.Bounds = .{ .width = area_width, .height = if (a.mode == .page) area_height else 0 };
        oldest.used = true;
        oldest.page = page;
        oldest.geometry = want;
        oldest.last_used = a.clock;
        oldest.drawn = document.raster.page(a.ctx.gpa, a.bytes, a.password.get(), page, bounds) catch null;
        return oldest;
    }

    /// What is to be marked now: 0 for nothing.
    fn markKey(a: *const App) u64 {
        if (!a.marking or a.query_len == 0) return 0;
        return std.hash.Wyhash.hash(0, a.query[0..a.query_len]) | 1;
    }

    /// Find the places to mark on a slot's page, if not already known.
    fn locateMarks(a: *App, slot: *Slot) void {
        const key = a.markKey();
        if (key == slot.spans_key) return;
        a.ctx.gpa.free(slot.spans);
        slot.spans = &.{};
        slot.spans_key = key;
        if (key != 0) slot.spans = match_marks.locate(a.ctx.gpa, a.bytes, a.password.get(), slot.page, a.query[0..a.query_len]) catch &.{};
    }

    /// Mark a slot's page and give it to the terminal, if what the terminal
    /// holds is not already that.
    fn upload(a: *App, slot: *Slot, index: usize) void {
        const picture = slot.drawn orelse return;
        const key = a.markKey();
        const line: ?usize = if (a.marking and slot.page == a.match_page) a.match_line else null;
        const decor = a.decorKey(slot.page);
        if (slot.held and slot.marked == key and slot.decor == decor and std.meta.eql(slot.line, line)) return;
        const gpa = a.ctx.gpa;
        a.locateMarks(slot);
        var marked: ?[]u8 = null;
        defer if (marked) |m| gpa.free(m);
        if (slot.spans.len > 0 or a.hasDecor(slot.page)) {
            marked = gpa.dupe(u8, picture.rgba) catch null;
            if (marked) |m| {
                a.paintDecor(m, picture.width, picture.height, slot.page);
                match_marks.paint(m, picture.width, picture.height, slot.spans, line);
            }
        }
        // Sent as whole cells: what a cell is not covered by would show the
        // terminal's own background beside the page.
        const padded = if (a.cell_known) document.raster.padToCells(gpa, marked orelse picture.rgba, picture.width, picture.height, a.cell_width, a.cell_height) catch null else null;
        defer if (padded) |p| if (p.rgba) |b| gpa.free(b);
        const sent_w = if (padded) |p| p.width else picture.width;
        const sent_h = if (padded) |p| p.height else picture.height;
        const sent = if (padded) |p| (p.rgba orelse (marked orelse picture.rgba)) else (marked orelse picture.rgba);
        var prepared = transfer.Prepared.init(a.ctx.io, gpa, a.method.?, sent_w, sent_h, sent);
        defer prepared.deinit(a.ctx.io, gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const first = a.image_id + @as(u32, @intCast(index)) * 2;
        const id = if (slot.held and slot.id == first) first + 1 else first;
        renderer.render(&out.writer, .kitty, prepared.image(), .{ .store = id, .reply_id = id }) catch return;
        // The reply also says the shared memory object has been read.
        var reply_buf: [1024]u8 = undefined;
        const reply = kg.exchange(a.session, out.written(), .{ .idle_timeout_ms = 3000 }, id, null, &reply_buf) catch return;
        if (reply) |r| if (!r.ok) return;
        // The id may be one still waiting to be deleted: it holds the new
        // picture now.
        var kept: usize = 0;
        for (a.stale[0..a.stale_len]) |old| {
            if (old == id) continue;
            a.stale[kept] = old;
            kept += 1;
        }
        a.stale_len = kept;
        if (slot.held and slot.id != id and a.stale_len < a.stale.len) {
            a.stale[a.stale_len] = slot.id;
            a.stale_len += 1;
        }
        slot.held = true;
        slot.id = id;
        slot.marked = key;
        slot.decor = decor;
        slot.line = line;
    }

    /// Decide what is on screen, and have the pictures for it ready.
    fn prepare(a: *App) void {
        a.parts_len = 0;
        if (a.doc == null or a.pageCount() == 0) return;
        a.page = @min(a.page, a.pageCount() - 1);
        // A changed size can leave the position past the end of its page.
        a.top = @min(a.top, a.pageRows(a.page) - 1);
        if (a.continuous) {
            var at = a.position();
            flow.settle(a.pages(), &at, a.viewRows());
            a.moveTo(at);
        } else a.top = @min(a.top, a.pageRows(a.page) -| a.viewRows());
        a.parts_len = flow.layout(a.pages(), a.position(), a.viewRows(), a.continuous, &a.parts).len;
        if (a.mode == .text) return;
        for (a.parts[0..a.parts_len]) |part| {
            const slot = a.slotFor(part.page);
            a.upload(slot, (@intFromPtr(slot) - @intFromPtr(&a.slots)) / @sizeOf(Slot));
        }
    }

    /// Scroll so that the current match is on screen. If its place on the
    /// picture is not known, quote its line instead.
    fn revealMatch(a: *App) void {
        if (!a.reveal) return;
        a.reveal = false;
        const line = a.match_line orelse return;
        if (a.doc == null) return;
        // The rows of the match within its page.
        var first = line;
        var last = line;
        if (a.mode != .text) {
            const slot = a.slotFor(a.match_page);
            const picture = slot.drawn orelse return;
            a.locateMarks(slot);
            for (slot.spans) |span| {
                if (span.line != line) continue;
                const r = match_marks.pixels(span, picture.width, picture.height);
                first = r.y0 / a.cell_height;
                last = (r.y1 -| 1) / a.cell_height;
                break;
            } else {
                a.needText(a.match_page, 1);
                var lines = std.mem.splitScalar(u8, a.pageText(a.match_page), '\n');
                var i: usize = 0;
                while (lines.next()) |l| : (i += 1) if (i == line) a.note("page {d}: {s}", .{ a.match_page + 1, l[0..@min(l.len, 150)] });
                first = 0;
                last = 0;
            }
        }
        a.ensureVisible(a.match_page, first, last);
    }

    const Area = struct { x: usize, y: usize, cols: usize, rows: usize };

    /// The cells one part's picture covers.
    fn pictureArea(a: *App, part: flow.Part) ?Area {
        const picture = a.slotFor(part.page).drawn orelse return null;
        const cols = @min((picture.width + a.cell_width - 1) / a.cell_width, a.cols);
        if (cols == 0 or part.rows == 0) return null;
        return .{ .x = (a.cols - cols) / 2, .y = 2 + part.y, .cols = cols, .rows = part.rows };
    }

    /// Show the held pictures on the cells left for them, and take the rest
    /// off the screen. Each is placed in blocks that go round menus and
    /// dialogs, so it does not matter whether the terminal can draw a picture
    /// under text (dkconsole draws every picture above it).
    fn placePictures(a: *App, w: *Io.Writer, screen: *const Screen) Io.Writer.Error!void {
        if (a.method == null) return;
        // Delete the placements but keep the pictures (d=i).
        for (a.slots) |slot| if (slot.held) try w.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{slot.id});
        for (a.parts[0..a.parts_len]) |part| {
            if (a.mode == .text) break;
            const area = a.pictureArea(part) orelse continue;
            const slot = a.slotFor(part.page);
            const picture = slot.drawn.?;
            // As it was sent, in whole cells.
            const pic_w = if (a.cell_known) (picture.width + a.cell_width - 1) / a.cell_width * a.cell_width else picture.width;
            const pic_h = if (a.cell_known) (picture.height + a.cell_height - 1) / a.cell_height * a.cell_height else picture.height;
            if (!slot.held) continue;
            var out: [max_blocks]root.tui.screen.Rect = undefined;
            const found = screen.blocks(.{ .x = area.x, .y = area.y, .cols = area.cols, .rows = area.rows }, .page, &out);
            for (found, 1..) |b, n| {
                const x: u32 = @intCast((b.x - area.x) * a.cell_width);
                const y: u32 = @intCast((part.first + b.y - area.y) * a.cell_height);
                if (x >= pic_w or y >= pic_h) continue;
                try w.print("\x1b[{d};{d}H", .{ b.y + 1, b.x + 1 });
                try kitty.writePlace(w, slot.id, .{
                    .placement_id = @intCast(n),
                    .crop = .{
                        .x = x,
                        .y = y,
                        .width = @min(pic_w - x, @as(u32, @intCast(b.cols)) * a.cell_width),
                        .height = @min(pic_h - y, @as(u32, @intCast(b.rows)) * a.cell_height),
                    },
                    // With a guessed cell size, let the terminal scale to the cells.
                    .columns = if (a.cell_known) null else @intCast(b.cols),
                    .rows = if (a.cell_known) null else @intCast(b.rows),
                }, .none);
            }
        }
        // Pictures replaced or dropped go once the new ones are in place.
        for (a.stale[0..a.stale_len]) |id| try kitty.writeDeleteImage(w, id, true, .none);
        a.stale_len = 0;
    }

    fn setMode(a: *App, mode: Mode) void {
        if (mode != .text and a.method == null) return a.note("this terminal shows no pictures", .{});
        // What was being chosen is counted differently in the other view.
        a.select = null;
        a.mode = mode;
        a.top = 0;
        a.left = 0;
        // Keep the current match in view.
        if (a.match_line != null) a.reveal = true;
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
        if (a.doc == null or a.pageCount() == 0) return;
        var at = a.position();
        flow.scroll(a.pages(), &at, by, a.viewRows(), a.continuous);
        a.moveTo(at);
    }

    fn setContinuous(a: *App, on: bool) void {
        a.continuous = on;
        a.bar.menus = if (on) &menus_continuous else &menus_paged;
    }

    /// Show the next (or previous) line holding the query, wrapping round.
    fn find(a: *App, forward: bool) void {
        const d = a.doc orelse return;
        const q = a.query[0..a.query_len];
        if (q.len == 0 or d.page_count == 0) return a.startPrompt(.find);
        a.marking = true;
        // Where to start: just past the current match, else the top of what
        // is on screen.
        var page = if (a.match_line != null) a.match_page else a.page;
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
                // A match on another page is shown from there.
                if (page != a.page and !a.onScreen(page)) {
                    a.page = page;
                    a.top = 0;
                }
                a.match_page = page;
                a.match_line = @intCast(b);
                a.reveal = true;
                a.left = 0;
                return;
            }
            page = if (forward) (page + 1) % d.page_count else (page + d.page_count - 1) % d.page_count;
            line = if (forward) 0 else std.math.maxInt(isize);
        }
        a.note("not found: {s}", .{q});
    }

    fn onScreen(a: *const App, page: usize) bool {
        for (a.parts[0..a.parts_len]) |part| if (part.page == page) return true;
        return false;
    }

    fn endSearch(a: *App) void {
        a.marking = false;
        a.match_line = null;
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
            .info => if (a.doc) |d| a.message("Document", "{s}\n\npages:      {d}\ncontents:   {d} entries\n\npinfo(1) shows more.", .{ baseName(a.path()), d.page_count, d.bookmarks.len }),
            .bookmarks => if (a.doc != null and a.doc.?.bookmarks.len > 0) {
                a.chosen_mark = 0;
                a.dialog = .bookmarks;
            } else a.note("this file holds no list of contents", .{}),
            .find => a.startPrompt(.find),
            .find_next => a.find(true),
            .find_previous => a.find(false),
            .clear_search => a.endSearch(),
            .continuous => {
                a.setContinuous(!a.continuous);
                saveSettings(a.ctx, .{ .continuous = a.continuous });
                a.note("continuous scrolling {s}", .{if (a.continuous) "on" else "off"});
            },
            .next_page => a.goToPage(a.page + 1),
            .previous_page => a.goToPage(a.page -| 1),
            .first_page => a.goToPage(0),
            .last_page => a.goToPage(std.math.maxInt(usize)),
            .go_to => a.startPrompt(.go_to),
            .show_keys => a.dialog = .{ .message = .{ .title = "Keys", .text = key_help } },
            .highlight => a.beginMark(false),
            .copy_path => a.fileAction(.copy_path),
            .print_path => a.fileAction(.print_path),
            .rename_file => a.fileAction(.rename),
            .trash_file => a.fileAction(.trash),
            .add_note => a.beginMark(true),
            .list_notes => a.openNotes(),
            .save_into_pdf => if (document.book.looksLike(a.bytes))
                a.note("this is a book: its notes stay in the file beside it", .{})
            else
                a.askSave(),
            .about => a.message("About", "pview (util-terminal) {s}\nUses pdf-zig, (c) 2026 Dakota James Owen Keeler,\npdfrender-zig, (c) 2026 its authors, and ebook-zig.", .{root.version}),
        }
    }

    // ---- input ----

    fn fileAction(a: *App, command: root.files.actions.Command) void {
        if (a.doc == null) return;
        a.fileResult(a.files.start(command, a.path()));
    }

    fn fileResult(a: *App, result: root.files.actions.Result) void {
        switch (result) {
            .none => {},
            .quit => a.quit = true,
            .send => |bytes| a.session.write(bytes) catch {},
            .renamed => |name| {
                if (name.len > a.path_buf.len) return;
                // The notes go with their document.
                var old: [4200]u8 = undefined;
                var new: [4200]u8 = undefined;
                const from = std.fmt.bufPrint(&old, "{s}" ++ notes.file_suffix, .{a.path()}) catch "";
                const to = std.fmt.bufPrint(&new, "{s}" ++ notes.file_suffix, .{name}) catch "";
                if (from.len > 0 and to.len > 0) {
                    const cwd = Io.Dir.cwd();
                    Io.Dir.renamePreserve(cwd, from, cwd, to, a.ctx.io) catch |e| {
                        // Notes already at the new name are not ours to replace: the
                        // marks stay with the old notes file, which is kept as it is.
                        const here = cwd.statFile(a.ctx.io, from, .{ .follow_symlinks = false }) catch null;
                        if (e != error.FileNotFound and here != null) {
                            a.notes_locked = true;
                            a.message("Notes", "{s}\nalready exists. The notes stay in\n{s}\nand will not be changed.", .{ baseName(to), baseName(from) });
                        }
                    };
                }
                @memcpy(a.path_buf[0..name.len], name);
                a.path_len = name.len;
            },
            .trashed => {
                a.files.farewell = true;
                a.quit = true;
            },
        }
    }

    /// A key while a new name is typed or a question waits.
    fn fileKey(a: *App, key: keys.Key) void {
        switch (key) {
            .char => |c| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch return;
                for (buf[0..n]) |b| a.fileResult(a.files.key(.{ .byte = b }));
            },
            .enter => a.fileResult(a.files.key(.enter)),
            .escape => a.fileResult(a.files.key(.escape)),
            .backspace => a.fileResult(a.files.key(.backspace)),
            .delete => a.fileResult(a.files.key(.delete)),
            .left => a.fileResult(a.files.key(.left)),
            .right => a.fileResult(a.files.key(.right)),
            .home => a.fileResult(a.files.key(.home)),
            .end => a.fileResult(a.files.key(.end)),
            else => {},
        }
    }

    fn handle(a: *App, key: keys.Key) void {
        if (a.files.busy()) return a.fileKey(key);
        a.files.clear();
        a.note_len = 0;
        switch (a.dialog) {
            .none => {},
            .prompt => |p| return a.promptKey(p, key),
            .message => {
                // A long text scrolls; anything else closes it.
                switch (key) {
                    .up => a.message_top -|= 1,
                    .down => a.message_top += 1,
                    .page_up => a.message_top -|= 10,
                    .page_down => a.message_top += 10,
                    .home => a.message_top = 0,
                    .end => a.message_top = std.math.maxInt(u16),
                    .mouse => |m| if (m.kind == .press) {
                        a.dialog = .none;
                    },
                    else => a.dialog = .none,
                }
                return;
            },
            .bookmarks => return a.bookmarkKey(key),
            .notes => return a.notesKey(key),
            .confirm_save => {
                if (key == .char and (key.char == 'y' or key.char == 'Y')) return a.saveIntoPdf();
                if (key == .mouse and key.mouse.kind != .press) return;
                a.dialog = .none;
                return;
            },
        }
        switch (a.bar.handle(key, a.cols)) {
            .consumed => return,
            .chosen => |action| return a.act(action),
            .ignored => {},
        }
        if (a.selectionKey(key)) return;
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
            .f2 => a.act(.rename_file),
            .f8, .delete => a.act(.trash_file),
            // Esc ends a search first; with none to end it leaves, like q.
            .escape => if (a.marking or a.match_line != null) a.endSearch() else {
                a.quit = true;
            },
            .ctrl => |c| switch (c) {
                'o' => a.act(.open),
                'f' => a.act(.find),
                'g' => a.act(.go_to),
                else => {},
            },
            .char => |c| switch (c) {
                'q' => a.quit = true,
                'y' => a.act(.copy_path),
                'P' => a.act(.print_path),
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
                'c' => a.act(.continuous),
                'h' => a.act(.highlight),
                'a' => a.act(.add_note),
                'l' => a.act(.list_notes),
                'j' => a.scroll(1),
                'k' => a.scroll(-1),
                else => {},
            },
            .mouse => |m| switch (m.kind) {
                .wheel_up => a.scroll(-3),
                .wheel_down => a.scroll(3),
                // The search controls on the status line, else choosing lines.
                .press => if (a.marking and a.select == null and m.y + 1 == a.rows) {
                    if (within(m.x, previous_button)) a.act(.find_previous);
                    if (within(m.x, next_button)) a.act(.find_next);
                    if (within(m.x, done_button)) a.endSearch();
                } else a.drag(m.x, m.y, false),
                .release => a.drag(m.x, m.y, true),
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
                if (m.x + 20 >= d.x + d.w and m.x + 14 < d.x + d.w) a.accept(purpose);
                if (m.x + 12 >= d.x + d.w and m.x + 2 < d.x + d.w) a.dialog = .none;
            },
            else => {},
        }
    }

    fn accept(a: *App, purpose: Dialog.Purpose) void {
        const value = a.field[0..a.field_len];
        a.dialog = .none;
        switch (purpose) {
            .open => if (value.len > 0) a.open(value, ""),
            .password => {
                const n = @min(value.len, a.typed_password.len);
                @memcpy(a.typed_password[0..n], value[0..n]);
                // The same candidate again, now with the password.
                std.mem.copyForwards(u8, &a.cand_password, a.typed_password[0..n]);
                a.cand_password_len = n;
                if (a.cand_len > 0) a.load(a.cand_buf[0..a.cand_len], a.cand_password[0..n]);
            },
            .find => if (value.len > 0) {
                const n = @min(value.len, a.query.len);
                @memcpy(a.query[0..n], value[0..n]);
                a.query_len = n;
                a.match_line = null;
                a.find(true);
            },
            .note => a.noteTyped(value),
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

    fn notesBox(a: *const App) Rect {
        const w = @min(a.cols, 76);
        const h = @max(4, @min(a.list.len + 3, a.rows -| 4));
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
            .message => |m| drawMessage(s, m.title, m.text, &a.message_top),
            .bookmarks => a.drawBookmarks(s),
            .notes => a.drawNotes(s),
            .confirm_save => {
                var buf: [300]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "Write {d} highlights and notes into\n{s}?\nThe PDF file itself will be changed.\n\ny saves, any other key cancels", .{ a.marks.items.len, clip(baseName(a.path()), 60) }) catch "Save into the PDF? y saves";
                var top: usize = 0;
                drawMessage(s, "Save into the PDF", text, &top);
            },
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
        const parts = a.parts[0..a.parts_len];
        // Between two pages, a faint line.
        for (parts) |part| {
            if (part.y > 0) s.fill(1, 2 + part.y - 1, s.cols -| 2, 1, '┄', .text);
        }
        if (a.mode != .text) {
            for (parts) |part| {
                if (a.pictureArea(part)) |r| {
                    s.fill(r.x, r.y, r.cols, r.rows, ' ', .page);
                } else _ = s.text(2, 2 + part.y, s.cols -| 4, "(this page cannot be drawn; press t for its text)", .text, 0);
            }
            a.drawScrollBar(s);
            return;
        }
        for (parts) |part| a.drawText(s, part);
        a.drawScrollBar(s);
    }

    fn drawNotes(a: *App, s: *Screen) void {
        const d = a.notesBox();
        s.box(d.x, d.y, d.w, d.h, "Highlights and notes", .dialog);
        const visible = d.h -| 3;
        const top = a.chosen_note -| (visible -| 1);
        for (0..visible) |row| {
            const i = top + row;
            if (i >= a.list.len) break;
            const e = a.list[i];
            const style: root.tui.screen.Style = if (i == a.chosen_note) .selected else .dialog;
            s.fill(d.x + 1, d.y + 1 + row, d.w - 2, 1, ' ', style);
            var buf: [600]u8 = undefined;
            const words = if (e.mark.note.len > 0) e.mark.note else e.mark.quote;
            const line = std.fmt.bufPrint(&buf, "{d:>4}  {s}{s}{s}", .{
                e.mark.page + 1,
                if (e.own == null) "[PDF] " else "",
                if (e.mark.note.len == 0 and e.mark.quote.len == 0) "(highlight)" else "",
                clip(words, 500),
            }) catch "";
            // One row for each, whatever the note holds.
            for (buf[0..line.len]) |*c| if (c.* == '\n') {
                c.* = ' ';
            };
            _ = s.text(d.x + 1, d.y + 1 + row, d.w -| 2, line, style, 0);
        }
        _ = s.text(d.x + 2, d.y + d.h -| 2, d.w -| 4, "Enter go to  e edit note  d delete  Esc close", .dialog, 0);
    }

    fn drawText(a: *App, s: *Screen, part: flow.Part) void {
        a.needText(part.page, 1);
        const q: []const u8 = if (a.marking) a.query[0..a.query_len] else "";
        var lines = std.mem.splitScalar(u8, a.pageText(part.page), '\n');
        var i: usize = 0;
        while (lines.next()) |line| : (i += 1) {
            if (i < part.first) continue;
            if (i >= part.first + part.rows) break;
            const row = part.y + i - part.first;
            _ = s.text(1, 2 + row, s.cols -| 3, line, .text, a.left);
            if (a.textStyle(part.page, i)) |style| {
                const used = @min(std.unicode.utf8CountCodepoints(line) catch line.len, s.cols -| 3);
                for (0..used) |x| s.cells[(2 + row) * s.cols + 1 + x].style = style;
            }
            // Mark the matches on screen.
            if (q.len == 0) continue;
            const current = part.page == a.match_page and a.match_line == i;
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
                            if (x < s.cols) s.cells[(2 + row) * s.cols + x].style = if (current) .selected else .highlight;
                        }
                    }
                    column += w;
                    j += n;
                }
            }
        }
    }

    /// How line `i` of a page shows as text: chosen, highlighted or plain.
    fn textStyle(a: *App, page: usize, i: usize) ?root.tui.screen.Style {
        if (a.select) |sel| if (sel.page == page) {
            const anchor = sel.anchor orelse sel.cursor;
            if (i >= @min(anchor, sel.cursor) and i <= @max(anchor, sel.cursor)) return .selected;
        };
        var any = a.marksInPdf(page).len > 0;
        for (a.marks.items) |m| any = any or m.page == page;
        if (!any) return null;
        const lines = a.linesOf(page);
        if (i >= lines.len) return null;
        const line = lines[i].rect orelse return null;
        for ([_][]const notes.Mark{ a.marksInPdf(page), a.marks.items }) |set| {
            for (set) |m| {
                if (m.page != page) continue;
                for (m.rects) |r| if (covers(r, line)) return .highlight;
            }
        }
        return null;
    }

    /// The page with the most rows on screen, for the status line.
    fn pageInView(a: *const App) usize {
        var page = a.page;
        var most: usize = 0;
        for (a.parts[0..a.parts_len]) |part| if (part.rows > most) {
            most = part.rows;
            page = part.page;
        };
        return page;
    }

    fn drawScrollBar(a: *App, s: *Screen) void {
        const view = a.viewRows();
        if (view <= 2 or a.parts_len == 0) return;
        const rows = a.pageRows(a.page);
        // How far through: by pages when they follow each other, else within
        // the page.
        const at, const total = if (a.continuous)
            .{ a.page * 1000 + a.top * 1000 / rows, a.pageCount() * 1000 }
        else
            .{ a.top, rows -| (view - 1) };
        const whole = a.continuous and a.pageCount() == 1 and rows <= view;
        if (total <= 1 or whole or (!a.continuous and rows <= view)) return;
        s.fill(s.cols - 1, 2, 1, view, '░', .bar);
        s.put(s.cols - 1, 2 + @min(view - 1, at * view / total), '█', .bar);
    }

    fn drawStatus(a: *App, s: *Screen) void {
        const y = s.rows -| 1;
        s.fill(0, y, s.cols, 1, ' ', .status);
        var buf: [96]u8 = undefined;
        const right = if (a.doc) |d|
            std.fmt.bufPrint(&buf, "Page {d}/{d} ", .{ a.pageInView() + 1, d.page_count }) catch ""
        else
            "";
        var found: [300]u8 = undefined;
        var left: []const u8 = "F1 Keys  F10 Menu  Ctrl-F Find  q Quit";
        if (a.marking and a.match_line != null) {
            // The buttons stay where the mouse handling expects them.
            left = std.fmt.bufPrint(&found, "{s}  {s}  {s}  page {d}: {s}", .{ previous_button.label, next_button.label, done_button.label, a.match_page + 1, a.query[0..a.query_len] }) catch left;
        }
        // A pending note comes before the search controls (the next key clears it).
        if (a.note_len > 0) left = a.note_buf[0..a.note_len];
        if (a.files.status()) |said| left = said;
        if (a.select) |sel| left = if (sel.box != null)
            "Box: arrows move (HJKL far)  v corner  Enter mark  a note  x words  Esc"
        else if (a.mode == .text)
            "Up/Down move  v stretch  Enter highlight  a note  Esc cancel"
        else
            "Arrows move  v select  V lines  x box  Enter mark  a note  Esc";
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
            .note => .{ "Note", "Note (Enter keeps it):" },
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
        s.box(d.x, d.y, d.w, d.h, "Contents", .dialog);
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

    /// A box of text, wrapped to the screen. A text taller than the screen
    /// scrolls: `top` is the first line shown and is kept in range.
    fn drawMessage(s: *Screen, title: []const u8, text: []const u8, top: *usize) void {
        const room = @min(s.cols -| 4, 76);
        var widest: usize = 20;
        var count: usize = 0;
        var lines = Wrapped{ .rest = text, .width = @max(room, 1) };
        while (lines.next()) |l| : (count += 1) widest = @max(widest, @min(l.len, room));
        const w = @min(s.cols, widest + 4);
        const h = @min(s.rows, count + 4);
        const shown = h -| 4;
        top.* = @min(top.*, count -| shown);
        const x = (s.cols - w) / 2;
        const y = (s.rows - h) / 2;
        s.box(x, y, w, h, title, .dialog);
        lines = .{ .rest = text, .width = @max(room, 1) };
        var row: usize = 0;
        var at: usize = 0;
        while (lines.next()) |l| : (at += 1) {
            if (at < top.*) continue;
            if (row >= shown) break;
            _ = s.text(x + 2, y + 1 + row, w -| 4, l, .dialog, 0);
            row += 1;
        }
        _ = s.text(x + (w -| 6) / 2, y + h -| 2, 6, "< OK >", .selected, 0);
    }
};

/// The lines of a text cut to `width` bytes at a space where there is one,
/// never inside a character; a newline always ends a line.
const Wrapped = struct {
    rest: []const u8,
    width: usize,
    done: bool = false,

    fn next(w: *Wrapped) ?[]const u8 {
        if (w.done) return null;
        const newline = std.mem.indexOfScalar(u8, w.rest, '\n');
        const whole = if (newline) |n| w.rest[0..n] else w.rest;
        if (whole.len <= w.width) {
            w.rest = if (newline) |n| w.rest[n + 1 ..] else "";
            if (newline == null) w.done = true;
            return whole;
        }
        var cut = clip(whole, w.width).len;
        if (std.mem.lastIndexOfScalar(u8, whole[0..@min(cut + 1, whole.len)], ' ')) |sp| if (sp > 0) {
            w.rest = w.rest[sp + 1 ..];
            return whole[0..sp];
        };
        if (cut == 0) cut = @min(whole.len, 1);
        w.rest = w.rest[cut..];
        return whole[0..cut];
    }
};

/// A control on the status line: its text and the column it starts in.
const Button = struct { label: []const u8, x: usize };
const previous_button: Button = .{ .label = "< N Prev >", .x = 1 };
const next_button: Button = .{ .label = "< n Next >", .x = 13 };
const done_button: Button = .{ .label = "< Esc Done >", .x = 25 };

fn within(x: usize, button: Button) bool {
    return x >= button.x and x < button.x + button.label.len;
}

/// Whether the middle of a line of text lies in a highlighted place.
fn covers(mark: notes.Rect, line: notes.Rect) bool {
    const middle = (line.y0 + line.y1) / 2;
    return middle >= mark.y0 and middle <= mark.y1 and mark.x0 < line.x1 and mark.x1 > line.x0;
}

/// At most `max` bytes of `text`, not cutting a character in two.
fn clip(text: []const u8, max: usize) []const u8 {
    var n = @min(max, text.len);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

/// Put `first` followed by `second` in the place of `path`, all or nothing.
fn replaceFile(io: Io, path: []const u8, permissions: Io.File.Permissions, first: []const u8, second: []const u8) !void {
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, first);
    try atomic.file.writeStreamingAll(io, second);
    try atomic.file.setPermissions(io, permissions);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

// ---- settings kept from one run to the next ----

const Settings = struct {
    continuous: bool = true,

    fn parse(text: []const u8) Settings {
        var s: Settings = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "continuous=no")) s.continuous = false;
            if (std.mem.eql(u8, line, "continuous=yes")) s.continuous = true;
        }
        return s;
    }
};

/// $XDG_CONFIG_HOME/util-terminal, or ~/.config/util-terminal.
fn settingsDir(ctx: cli.Context, buf: []u8) ?[]const u8 {
    if (cli.getenv(ctx, "XDG_CONFIG_HOME")) |dir| if (std.fs.path.isAbsolute(dir))
        return std.fmt.bufPrint(buf, "{s}/util-terminal", .{dir}) catch null;
    const home = cli.getenv(ctx, "HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/util-terminal", .{home}) catch null;
}

fn loadSettings(ctx: cli.Context) Settings {
    var dir_buf: [4096]u8 = undefined;
    var path_buf: [4200]u8 = undefined;
    const dir = settingsDir(ctx, &dir_buf) orelse return .{};
    const path = std.fmt.bufPrint(&path_buf, "{s}/pview", .{dir}) catch return .{};
    var text: [1024]u8 = undefined;
    return Settings.parse(Io.Dir.cwd().readFile(ctx.io, path, &text) catch return .{});
}

/// Not being able to save is no reason to disturb the reader.
fn saveSettings(ctx: cli.Context, s: Settings) void {
    var dir_buf: [4096]u8 = undefined;
    var path_buf: [4200]u8 = undefined;
    const dir = settingsDir(ctx, &dir_buf) orelse return;
    const path = std.fmt.bufPrint(&path_buf, "{s}/pview", .{dir}) catch return;
    Io.Dir.cwd().createDirPath(ctx.io, dir) catch return;
    const data = if (s.continuous) "continuous=yes\n" else "continuous=no\n";
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch {};
}

fn baseName(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

const enter_screen = "\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h";
const leave_screen = "\x1b[?1006l\x1b[?1000l\x1b[?25h\x1b[?1049l";

pub fn main(ctx: cli.Context) u8 {
    var password: document.input.Password = .{};
    var password_file: ?[]const u8 = null;
    var text_only = false;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "ht", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "text", .id = 't' },
        .{ .name = "password-file", .arg = .required, .id = 1100 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "pview (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            1100 => password_file = o.arg.?,
            't' => text_only = true,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .one = true, .viewer = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len > 1) {
        getopt.usageError(ctx, "extra operand '{s}'", .{files[1]});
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

    var names: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer names.deinit();
    var acting: root.files.actions.Actions = .{
        .io = ctx.io,
        .gpa = ctx.gpa,
        .arena = names.allocator(),
        .home = cli.getenv(ctx, "HOME") orelse "",
        .xdg_data_home = cli.getenv(ctx, "XDG_DATA_HOME"),
    };
    // After the terminal is given back: defers run last first.
    defer acting.printPicked();
    var session = Session.open(ctx.io) catch {
        safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    defer session.close();

    const app = ctx.gpa.create(App) catch return 4;
    defer ctx.gpa.destroy(app);
    app.* = .{ .ctx = ctx, .session = &session, .files = &acting, .arena = .init(ctx.gpa), .marks_arena = .init(ctx.gpa), .list_arena = .init(ctx.gpa) };
    defer app.arena.deinit();
    defer app.marks_arena.deinit();
    defer app.list_arena.deinit();
    defer app.marks.deinit(ctx.gpa);
    defer app.forgetPicture();
    var fonts: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer fonts.deinit();
    // Needed to lay out a book, with pictures or without.
    document.raster.loadFonts(ctx.io, fonts.allocator());
    if (graphics) {
        const chosen = (transfer.choose(&session, ctx.gpa, .auto, cli.getenv(ctx, "SSH_CONNECTION") != null, true, 1000) catch |e|
            return if (e == error.Interrupted) 130 else 4) orelse .inline_data;
        app.method = transfer.orCompressed(&session, ctx.gpa, chosen, 1000) catch |e|
            return if (e == error.Interrupted) 130 else 4;
        app.mode = .page;
        // An id of this run's own, so other pictures are left alone.
        app.image_id = 0x50_0000 + (@as(u32, @intCast(std.os.linux.getpid())) & 0x7_ffff) * (max_slots * 2);
    }
    app.setContinuous(loadSettings(ctx).continuous);
    // `password.text` points into `password.buf`, which outlives the app.
    app.password.text = password.text;

    var screen: Screen = .{};
    defer screen.deinit(ctx.gpa);
    var out: Io.Writer.Allocating = .init(ctx.gpa);
    defer out.deinit();
    const colour = cli.getenv(ctx, "NO_COLOR") == null;

    if (files.len == 1) app.open(files[0], password.text);
    // A file named on the command line that cannot be opened at all ends the
    // program, with the reason where it can be read afterwards.
    if (files.len == 1 and app.doc == null and app.dialog == .message) {
        safe_text.warn(ctx, "{s}: cannot be opened", .{files[0]});
        return 1;
    }

    session.write(enter_screen) catch return 4;
    defer session.write(leave_screen) catch {};
    defer if (app.method != null) {
        var buf: [1024]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        for (0..max_slots * 2) |i| kitty.writeDeleteImage(&w, app.image_id + @as(u32, @intCast(i)), true, .none) catch {};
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
            app.revealMatch();
            app.prepare();
            app.draw(&screen);
            out.clearRetainingCapacity();
            // Synchronized output (mode 2026), ignored where unknown.
            out.writer.writeAll("\x1b[?2026h") catch return 4;
            screen.write(&out.writer, colour) catch return 4;
            app.placePictures(&out.writer, &screen) catch return 4;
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

test "settings are read, and what is not understood is ignored" {
    try std.testing.expect(Settings.parse("").continuous);
    try std.testing.expect(!Settings.parse("colour=red\ncontinuous=no\n").continuous);
}

test "the status line buttons do not overlap" {
    try std.testing.expect(previous_button.x + previous_button.label.len < next_button.x);
    try std.testing.expect(next_button.x + next_button.label.len < done_button.x);
}

test "help names the options" {
    try std.testing.expect(std.mem.indexOf(u8, help_text, "--password-file") != null);
}

test "a long note is wrapped at spaces and never inside a character" {
    var w: Wrapped = .{ .rest = "alpha beta gamma\nx", .width = 10 };
    try std.testing.expectEqualStrings("alpha beta", w.next().?);
    try std.testing.expectEqualStrings("gamma", w.next().?);
    try std.testing.expectEqualStrings("x", w.next().?);
    try std.testing.expect(w.next() == null);
    var v: Wrapped = .{ .rest = "ééééé", .width = 5 };
    try std.testing.expectEqualStrings("éé", v.next().?);
    try std.testing.expectEqualStrings("éé", v.next().?);
    try std.testing.expectEqualStrings("é", v.next().?);
    try std.testing.expect(v.next() == null);
}
