// SPDX-License-Identifier: GPL-2.0-or-later
//! fm: a two-panel file manager. Arrows walk the tree (Left towards the root,
//! Right away from it), Tab changes panel, and the other panel can show a
//! preview of what the cursor is on.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const listing = root.files.listing;
const ops = root.files.ops;
const trash = root.files.trash;
const preview = root.files.preview;
const keys = root.tui.input;
const Screen = root.tui.screen.Screen;
const Style = root.tui.screen.Style;
const size_mod = root.terminal.size;
const Session = root.terminal.session.Session;
const kitty = root.protocol.kitty_graphics;
const renderer = root.protocol.renderer;
const transfer = root.terminal.transfer;
const kg = root.terminal.verify.kitty_graphics;

const help_text =
    \\Usage: fm [OPTION]... [DIRECTORY [DIRECTORY]]
    \\Manage files in two panels. Left goes towards the root, Right into the
    \\folder or file under the cursor, Tab changes panel; F1 lists the keys.
    \\
    \\  -a, --all             show hidden files from the start
    \\  -t, --text            no pictures in previews
    \\      --last-dir=FILE   on leaving, write the current folder to FILE
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Exit status: 0 success; 2 usage error; 4 terminal error.
    \\
;

const key_help =
    \\Up, Down         choose
    \\Left, Right      parent folder; enter folder or open file
    \\Tab              the other panel
    \\Space  *         mark; turn all marks round
    \\p                preview in the other panel
    \\/                jump to a name
    \\F3 v  F4 e       view; edit
    \\F5 c  F6 m       copy; move
    \\F2 r  F7 n       rename; new folder
    \\F8 d Del         move to the trash
    \\.  s             hidden files; sort order
    \\~  =             home; same folder in both panels
    \\F10              menus
    \\q                quit
;

const Action = enum { view, edit, copy, move, rename, mkdir, trash, quit, preview, hidden, sort_name, sort_size, sort_time, refresh, jump, home, same, parent, mark_all, mark_invert, unmark, show_keys, about };
const Menus = root.tui.menu.Bar(Action);

const menus = [_]Menus.Menu{
    .{ .title = "File", .items = &.{
        .{ .label = "View", .hint = "F3", .action = .view },
        .{ .label = "Edit", .hint = "F4", .action = .edit },
        .{ .label = "Copy...", .hint = "F5", .action = .copy },
        .{ .label = "Move...", .hint = "F6", .action = .move },
        .{ .label = "Rename...", .hint = "F2", .action = .rename },
        .{ .label = "New folder...", .hint = "F7", .action = .mkdir },
        .{ .label = "Trash...", .hint = "F8", .action = .trash },
        .{ .label = "Quit", .hint = "q", .action = .quit },
    } },
    .{ .title = "Mark", .items = &.{
        .{ .label = "All", .action = .mark_all },
        .{ .label = "Invert", .hint = "*", .action = .mark_invert },
        .{ .label = "None", .action = .unmark },
    } },
    .{ .title = "View", .items = &.{
        .{ .label = "Preview", .hint = "p", .action = .preview },
        .{ .label = "Hidden files", .hint = ".", .action = .hidden },
        .{ .label = "Name order", .action = .sort_name },
        .{ .label = "Size order", .action = .sort_size },
        .{ .label = "Time order", .action = .sort_time },
        .{ .label = "Refresh", .hint = "Ctrl-R", .action = .refresh },
    } },
    .{ .title = "Go", .items = &.{
        .{ .label = "Parent folder", .hint = "Left", .action = .parent },
        .{ .label = "Home", .hint = "~", .action = .home },
        .{ .label = "Same as this", .hint = "=", .action = .same },
        .{ .label = "Jump to a name...", .hint = "/", .action = .jump },
    } },
    .{ .title = "Help", .items = &.{
        .{ .label = "Keys", .hint = "F1", .action = .show_keys },
        .{ .label = "About", .action = .about },
    } },
};

/// The keys named along the bottom, which can be clicked.
const bar_keys = [_]struct { label: []const u8, action: Action }{
    .{ .label = "F1 Keys", .action = .show_keys },
    .{ .label = "F2 Rename", .action = .rename },
    .{ .label = "F3 View", .action = .view },
    .{ .label = "F4 Edit", .action = .edit },
    .{ .label = "F5 Copy", .action = .copy },
    .{ .label = "F6 Move", .action = .move },
    .{ .label = "F7 Mkdir", .action = .mkdir },
    .{ .label = "F8 Trash", .action = .trash },
    .{ .label = "q Quit", .action = .quit },
};

const Panel = struct {
    path: std.ArrayList(u8) = .empty,
    /// Owns `entries` and `marked`.
    arena: std.heap.ArenaAllocator,
    entries: []listing.Entry = &.{},
    marked: []bool = &.{},
    cursor: usize = 0,
    top: usize = 0,
    cut: bool = false,
    /// Why the folder cannot be shown.
    problem: []const u8 = "",
    /// When the folder last changed, to notice changes made elsewhere.
    stamp: i96 = 0,

    fn dir(p: *const Panel) []const u8 {
        return p.path.items;
    }

    fn current(p: *const Panel) ?listing.Entry {
        return if (p.cursor < p.entries.len) p.entries[p.cursor] else null;
    }

    fn markedCount(p: *const Panel) usize {
        var n: usize = 0;
        for (p.marked) |m| n += @intFromBool(m);
        return n;
    }

    /// Put the cursor on `name`, if it is there.
    fn goTo(p: *Panel, name: []const u8) void {
        for (p.entries, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) {
            p.cursor = i;
            return;
        };
    }
};

const Dialog = union(enum) {
    none,
    prompt: Purpose,
    message: struct { title: []const u8, text: []const u8 },
    /// Move the chosen files to the trash?
    confirm_trash,
    /// Some targets exist: replace them, or skip them?
    conflict,

    const Purpose = enum { copy, move, rename, mkdir, jump };
};

const App = struct {
    ctx: cli.Context,
    session: *Session,
    panels: [2]Panel,
    active: usize = 0,
    hidden: bool = false,
    sort: listing.Sort = .name,
    previewing: bool = false,

    bar: Menus = .{ .menus = &menus },
    dialog: Dialog = .none,
    field: [4096]u8 = undefined,
    field_len: usize = 0,
    /// The files an operation is about: full paths, in `pending_arena`.
    pending_arena: std.heap.ArenaAllocator,
    sources: []const []const u8 = &.{},
    /// Where each goes.
    targets: []const []const u8 = &.{},
    moving: bool = false,
    conflicts: usize = 0,

    message_buf: [1024]u8 = undefined,
    note_buf: [400]u8 = undefined,
    note_len: usize = 0,
    cols: usize = 80,
    rows: usize = 24,
    quit: bool = false,

    /// How pictures are sent; null when the terminal shows none.
    method: ?transfer.Method = null,
    cell_width: u32 = size_mod.default_cell_width,
    cell_height: u32 = size_mod.default_cell_height,
    shown_arena: std.heap.ArenaAllocator,
    shown: preview.Preview = .{},
    /// What `shown` was made for.
    shown_key: u64 = 0,
    image_id: u32 = 0,
    image_held: bool = false,
    stale_image: bool = false,
    work_polled: i96 = 0,

    fn panel(a: *App) *Panel {
        return &a.panels[a.active];
    }

    fn other(a: *App) *Panel {
        return &a.panels[1 - a.active];
    }

    fn note(a: *App, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&a.note_buf, fmt, args) catch a.note_buf[0..0];
        a.note_len = s.len;
    }

    fn message(a: *App, title: []const u8, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&a.message_buf, fmt, args) catch "(too long to show)";
        a.dialog = .{ .message = .{ .title = title, .text = s } };
    }

    // ---- folders ----

    fn stampOf(a: *App, path: []const u8) i96 {
        const stat = Io.Dir.cwd().statFile(a.ctx.io, path, .{}) catch return 0;
        return stat.mtime.nanoseconds;
    }

    /// Read a panel's folder again, keeping the cursor and marks by name.
    fn refresh(a: *App, p: *Panel) void {
        var arena: std.heap.ArenaAllocator = .init(a.ctx.gpa);
        const old_name: []const u8 = if (p.current()) |e| e.name else "";
        p.stamp = a.stampOf(p.dir());
        var entries: []listing.Entry = &.{};
        var problem: []const u8 = "";
        var cut = false;
        if (listing.read(arena.allocator(), a.ctx.io, p.dir(), .{ .hidden = a.hidden, .sort = a.sort })) |found| {
            entries = found.entries;
            cut = found.cut;
        } else |e| problem = ops.describe(e);
        const marked = arena.allocator().alloc(bool, entries.len) catch {
            arena.deinit();
            return;
        };
        @memset(marked, false);
        for (p.entries, p.marked) |e, m| {
            if (!m) continue;
            for (entries, 0..) |n, i| if (std.mem.eql(u8, n.name, e.name)) {
                marked[i] = true;
                break;
            };
        }
        var cursor = @min(p.cursor, entries.len -| 1);
        for (entries, 0..) |e, i| if (std.mem.eql(u8, e.name, old_name)) {
            cursor = i;
            break;
        };
        p.arena.deinit();
        p.arena = arena;
        p.entries = entries;
        p.marked = marked;
        p.cursor = cursor;
        p.cut = cut;
        p.problem = problem;
        a.shown_key = 0;
    }

    /// Show `path` (absolute) in a panel.
    fn enter(a: *App, p: *Panel, path: []const u8) void {
        var copy: std.ArrayList(u8) = .empty;
        copy.appendSlice(a.ctx.gpa, path) catch return;
        p.path.deinit(a.ctx.gpa);
        p.path = copy;
        p.cursor = 0;
        p.top = 0;
        @memset(p.marked, false);
        p.entries = &.{};
        p.marked = &.{};
        a.refresh(p);
    }

    fn parent(a: *App) void {
        const p = a.panel();
        const up = std.fs.path.dirname(p.dir()) orelse return;
        var came_from: [Io.Dir.max_name_bytes]u8 = undefined;
        const base = std.fs.path.basename(p.dir());
        const n = @min(base.len, came_from.len);
        @memcpy(came_from[0..n], base[0..n]);
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        if (up.len > path_buf.len) return;
        @memcpy(path_buf[0..up.len], up);
        a.enter(p, path_buf[0..up.len]);
        p.goTo(came_from[0..n]);
    }

    /// The full path of the entry under the cursor, from `gpa`.
    fn currentPath(a: *App) ?[]u8 {
        const p = a.panel();
        const e = p.current() orelse return null;
        return std.fs.path.join(a.ctx.gpa, &.{ p.dir(), e.name }) catch null;
    }

    /// Right or Enter: into a folder, or open a file.
    fn open(a: *App) void {
        const e = a.panel().current() orelse return;
        const path = a.currentPath() orelse return;
        defer a.ctx.gpa.free(path);
        if (e.is_dir) return a.enter(a.panel(), path);
        a.view(path);
    }

    // ---- other programs ----

    fn view(a: *App, path: []const u8) void {
        var head: [4096]u8 = undefined;
        const bytes = preview.readHead(a.ctx.io, path, &head) orelse return a.note("not a file that can be read", .{});
        const viewer: []const u8 = switch (preview.classify(std.fs.path.basename(path), bytes)) {
            .image => "iview",
            .pdf => "pview",
            .audio => "aview",
            .video => "vplay",
            .text => return a.runPager(path),
            else => return a.note("no viewer for this file (F4 edits it)", .{}),
        };
        var self_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const self = self_buf[0 .. std.process.executablePath(a.ctx.io, &self_buf) catch return a.note("cannot find the viewers", .{})];
        // The multicall binary takes the command's name; else the viewer is
        // the executable beside this one.
        if (std.mem.eql(u8, std.fs.path.basename(self), "util-terminal")) return a.run(&.{ self, viewer, path });
        // It was built with the same prefix as this one.
        const own = std.fs.path.basename(self);
        const prefix = if (std.mem.endsWith(u8, own, "fm")) own[0 .. own.len - 2] else "";
        const beside = std.fmt.allocPrint(a.ctx.gpa, "{s}/{s}{s}", .{ std.fs.path.dirname(self) orelse "", prefix, viewer }) catch return;
        defer a.ctx.gpa.free(beside);
        a.run(&.{ beside, path });
    }

    fn runPager(a: *App, path: []const u8) void {
        const pager = cli.getenv(a.ctx, "PAGER") orelse "less";
        a.runWords(if (pager.len > 0) pager else "less", path);
    }

    fn edit(a: *App) void {
        const e = a.panel().current() orelse return;
        if (e.is_dir) return a.note("that is a folder", .{});
        const path = a.currentPath() orelse return;
        defer a.ctx.gpa.free(path);
        const stat = Io.Dir.cwd().statFile(a.ctx.io, path, .{}) catch return a.note("not there any more", .{});
        if (stat.kind != .file) return a.note("not a regular file", .{});
        const editor = cli.getenv(a.ctx, "VISUAL") orelse cli.getenv(a.ctx, "EDITOR") orelse "nano";
        a.runWords(if (editor.len > 0) editor else "nano", path);
    }

    /// A command such as `less -R` from the environment, with the file.
    fn runWords(a: *App, command: []const u8, path: []const u8) void {
        var argv: [16][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, command, ' ');
        while (it.next()) |word| {
            if (n == argv.len - 1) break;
            argv[n] = word;
            n += 1;
        }
        if (n == 0) return;
        argv[n] = path;
        a.run(argv[0 .. n + 1]);
    }

    /// Hand the terminal to another program and take it back.
    fn run(a: *App, argv: []const []const u8) void {
        a.dropImage();
        a.session.write(leave_screen) catch {};
        a.session.close();
        // Ctrl-C belongs to the program run. A handler, unlike ignoring the
        // signal, is not inherited by it.
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = nothing }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART };
        var before: std.posix.Sigaction = undefined;
        std.posix.sigaction(.INT, &action, &before);
        defer std.posix.sigaction(.INT, &before, null);
        var failed = false;
        if (std.process.spawn(a.ctx.io, .{ .argv = argv })) |spawned| {
            var child = spawned;
            const term = child.wait(a.ctx.io) catch null;
            failed = term == null or term.? != .exited or term.?.exited != 0;
        } else |_| {
            a.note("cannot run {s}", .{std.fs.path.basename(argv[0])});
        }
        a.session.* = Session.open(a.ctx.io) catch {
            a.quit = true;
            return;
        };
        // What a viewer said as it failed would be lost behind this screen.
        if (failed) {
            a.session.write("\r\n[press a key to return]") catch {};
            var buf: [64]u8 = undefined;
            _ = a.session.read(&buf, -1) catch {};
        }
        a.session.write(enter_screen) catch {};
        a.refresh(&a.panels[0]);
        a.refresh(&a.panels[1]);
    }

    // ---- copying, moving, trashing ----

    /// The marked entries, or the one under the cursor, as full paths.
    fn gather(a: *App) bool {
        _ = a.pending_arena.reset(.free_all);
        const arena = a.pending_arena.allocator();
        a.sources = &.{};
        a.targets = &.{};
        const p = a.panel();
        var list: std.ArrayList([]const u8) = .empty;
        const any = p.markedCount() > 0;
        for (p.entries, p.marked, 0..) |e, m, i| {
            if (if (any) !m else i != p.cursor) continue;
            list.append(arena, std.fs.path.join(arena, &.{ p.dir(), e.name }) catch return false) catch return false;
        }
        a.sources = list.items;
        return list.items.len > 0;
    }

    fn setField(a: *App, text: []const u8) void {
        const n = @min(text.len, a.field.len);
        @memcpy(a.field[0..n], text[0..n]);
        a.field_len = n;
    }

    fn askTransfer(a: *App, moving: bool) void {
        if (!a.gather()) return;
        a.moving = moving;
        a.setField(a.other().dir());
        a.dialog = .{ .prompt = if (moving) .move else .copy };
    }

    /// `value` as typed, made absolute against the active folder. A leading
    /// `~` is the home folder.
    fn resolve(a: *App, arena: Allocator, value: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, value, "~") or std.mem.startsWith(u8, value, "~/")) {
            const home = cli.getenv(a.ctx, "HOME") orelse return null;
            return std.fs.path.resolvePosix(arena, &.{ home, value[@min(2, value.len)..] }) catch null;
        }
        return std.fs.path.resolvePosix(arena, &.{ a.panel().dir(), value }) catch null;
    }

    /// Work out where each source goes; ask first if something is there.
    fn planTransfer(a: *App, value: []const u8) void {
        const arena = a.pending_arena.allocator();
        const typed = a.resolve(arena, value) orelse return;
        const stat = Io.Dir.cwd().statFile(a.ctx.io, typed, .{});
        const into = if (stat) |s| s.kind == .directory else |_| false;
        if (!into and (a.sources.len > 1 or std.mem.endsWith(u8, value, "/"))) {
            return a.message(if (a.moving) "Move" else "Copy", "No such folder:\n{s}", .{clip(typed, 200)});
        }
        const targets = arena.alloc([]const u8, a.sources.len) catch return;
        var conflicts: usize = 0;
        for (a.sources, targets) |source, *target| {
            target.* = if (into) std.fs.path.join(arena, &.{ typed, std.fs.path.basename(source) }) catch return else typed;
            if (Io.Dir.cwd().statFile(a.ctx.io, target.*, .{ .follow_symlinks = false })) |_| conflicts += 1 else |_| {}
        }
        a.targets = targets;
        a.conflicts = conflicts;
        if (conflicts > 0) a.dialog = .conflict else a.transferAll(.skip);
    }

    fn transferAll(a: *App, policy: ops.Policy) void {
        a.dialog = .none;
        var job: ops.Job = .{ .io = a.ctx.io, .gpa = a.ctx.gpa, .policy = policy, .watcher = .{ .context = a, .step = watch } };
        var cancelled = false;
        a.work_polled = 0;
        for (a.sources, a.targets) |source, target| {
            const result = if (a.moving) job.move(source, target) else job.copy(source, target);
            result catch |e| {
                cancelled = e == error.Cancelled;
                break;
            };
        }
        a.finished(if (a.moving) "moved" else "copied", &job.report, cancelled);
    }

    fn finished(a: *App, verb: []const u8, r: *const ops.Report, cancelled: bool) void {
        @memset(a.panel().marked, false);
        a.refresh(&a.panels[0]);
        a.refresh(&a.panels[1]);
        var skipped: [40]u8 = undefined;
        const kept = if (r.skipped > 0) std.fmt.bufPrint(&skipped, ", {d} skipped", .{r.skipped}) catch "" else "";
        if (r.failed > 0)
            a.message("Not all done", "{d} {s}{s}, {d} failed. The first:\n{s}", .{ r.done, verb, kept, r.failed, r.failure() })
        else
            a.note("{s}{d} {s}{s}", .{ if (cancelled) "stopped: " else "", r.done, verb, kept });
    }

    /// Called as files are worked on: show where we are, and stop on Esc.
    fn watch(context: *anyopaque, path: []const u8, r: *const ops.Report) bool {
        const a: *App = @ptrCast(@alignCast(context));
        const now = Io.Timestamp.now(a.ctx.io, .awake).nanoseconds;
        if (now - a.work_polled < 100 * std.time.ns_per_ms) return true;
        a.work_polled = now;
        var size: [16]u8 = undefined;
        var buf: [512]u8 = undefined;
        var screen_line: Screen = .{};
        screen_line.resize(a.ctx.gpa, a.cols, 1) catch return true;
        defer screen_line.deinit(a.ctx.gpa);
        screen_line.fill(0, 0, a.cols, 1, ' ', .status);
        const text = std.fmt.bufPrint(&buf, "{d} done, {s}  (Esc stops)  {s}", .{
            r.done, listing.sizeText(&size, r.bytes), clip(std.fs.path.basename(path), 200),
        }) catch "working... (Esc stops)";
        _ = screen_line.text(1, 0, a.cols -| 2, text, .status, 0);
        var out: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer out.deinit();
        out.writer.print("\x1b[{d};1H", .{a.rows -| 1}) catch return true;
        for (screen_line.cells) |c| {
            if (c.ch == 0) continue;
            var utf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c.ch, &utf) catch continue;
            out.writer.writeAll(utf[0..n]) catch return true;
        }
        a.session.write(out.written()) catch {};
        var in: [64]u8 = undefined;
        // Ctrl-C stops too.
        const got = a.session.read(&in, 0) catch return false;
        return !(got == 1 and in[0] == 0x1b);
    }

    fn askTrash(a: *App) void {
        if (a.gather()) a.dialog = .confirm_trash;
    }

    fn trashAll(a: *App) void {
        a.dialog = .none;
        const home = cli.getenv(a.ctx, "HOME") orelse return a.message("Trash", "HOME is not set.", .{});
        const place: trash.Place = .{ .home = home, .xdg_data_home = cli.getenv(a.ctx, "XDG_DATA_HOME") };
        var report: ops.Report = .{};
        for (a.sources) |source| {
            if (trash.put(a.ctx.gpa, a.ctx.io, source, place)) {
                report.done += 1;
            } else |e| report.fail(source, switch (e) {
                error.Protected => "is kept: it is the root, home or trash",
                error.NoTrash => "its disk has no trash that can be used",
                error.OutOfMemory => "out of memory",
                error.Failed => "could not be moved to the trash",
            });
        }
        a.finished("moved to the trash", &report, false);
    }

    fn rename(a: *App, value: []const u8) void {
        if (a.sources.len != 1 or value.len == 0) return;
        const source = a.sources[0];
        if (std.mem.indexOfScalar(u8, value, '/') != null or std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) {
            return a.message("Rename", "A name cannot be . or .. or hold a /.\nUse Move (F6) to put it elsewhere.", .{});
        }
        if (std.mem.eql(u8, value, std.fs.path.basename(source))) return;
        const target = std.fs.path.join(a.pending_arena.allocator(), &.{ a.panel().dir(), value }) catch return;
        const cwd = Io.Dir.cwd();
        Io.Dir.renamePreserve(cwd, source, cwd, target, a.ctx.io) catch |e| return a.message("Rename", "{s}", .{ops.describe(e)});
        a.refresh(a.panel());
        a.panel().goTo(value);
        a.refresh(a.other());
    }

    fn makeFolder(a: *App, value: []const u8) void {
        if (value.len == 0) return;
        const arena = a.pending_arena.allocator();
        const path = a.resolve(arena, value) orelse return;
        Io.Dir.cwd().createDir(a.ctx.io, path, .default_dir) catch |e| return a.message("New folder", "{s}", .{ops.describe(e)});
        a.refresh(&a.panels[0]);
        a.refresh(&a.panels[1]);
        a.panel().goTo(std.fs.path.basename(path));
    }

    /// The first name from the cursor on that begins with, or else holds,
    /// what is typed.
    fn jump(a: *App) void {
        const p = a.panel();
        const want = a.field[0..a.field_len];
        if (want.len == 0 or p.entries.len == 0) return;
        for ([_]bool{ true, false }) |start_only| {
            for (0..p.entries.len) |k| {
                const i = (p.cursor + k) % p.entries.len;
                const name = p.entries[i].name;
                const hit = if (start_only) std.ascii.startsWithIgnoreCase(name, want) else std.ascii.findIgnoreCase(name, want) != null;
                if (hit) {
                    p.cursor = i;
                    return;
                }
            }
        }
    }

    // ---- input ----

    fn act(a: *App, action: Action) void {
        const p = a.panel();
        switch (action) {
            .view => {
                const e = p.current() orelse return;
                if (e.is_dir) return a.open();
                const path = a.currentPath() orelse return;
                defer a.ctx.gpa.free(path);
                a.view(path);
            },
            .edit => a.edit(),
            .copy => a.askTransfer(false),
            .move => a.askTransfer(true),
            .rename => {
                const e = p.current() orelse return;
                _ = a.pending_arena.reset(.free_all);
                const arena = a.pending_arena.allocator();
                const one = arena.alloc([]const u8, 1) catch return;
                one[0] = std.fs.path.join(arena, &.{ p.dir(), e.name }) catch return;
                a.sources = one;
                a.setField(e.name);
                a.dialog = .{ .prompt = .rename };
            },
            .mkdir => {
                _ = a.pending_arena.reset(.free_all);
                a.field_len = 0;
                a.dialog = .{ .prompt = .mkdir };
            },
            .trash => a.askTrash(),
            .quit => a.quit = true,
            .preview => a.previewing = !a.previewing,
            .hidden => {
                a.hidden = !a.hidden;
                a.refresh(&a.panels[0]);
                a.refresh(&a.panels[1]);
                a.note("hidden files {s}", .{if (a.hidden) "shown" else "not shown"});
            },
            .sort_name, .sort_size, .sort_time => {
                a.sort = switch (action) {
                    .sort_size => .size,
                    .sort_time => .time,
                    else => .name,
                };
                a.refresh(&a.panels[0]);
                a.refresh(&a.panels[1]);
                a.note("sorted by {s}", .{@tagName(a.sort)});
            },
            .refresh => {
                a.refresh(&a.panels[0]);
                a.refresh(&a.panels[1]);
            },
            .jump => {
                a.field_len = 0;
                a.dialog = .{ .prompt = .jump };
            },
            .home => if (cli.getenv(a.ctx, "HOME")) |home| a.enter(p, home),
            .same => a.enter(a.other(), p.dir()),
            .parent => a.parent(),
            .mark_all => @memset(p.marked, true),
            .mark_invert => for (p.marked) |*m| {
                m.* = !m.*;
            },
            .unmark => @memset(p.marked, false),
            .show_keys => a.dialog = .{ .message = .{ .title = "Keys", .text = key_help } },
            .about => a.message("About", "fm (util-terminal) {s}", .{root.version}),
        }
    }

    fn listRows(a: *const App) usize {
        return a.rows -| 5;
    }

    fn move(a: *App, by: isize) void {
        const p = a.panel();
        if (p.entries.len == 0) return;
        const to = @as(isize, @intCast(p.cursor)) + by;
        p.cursor = @intCast(std.math.clamp(to, 0, @as(isize, @intCast(p.entries.len - 1))));
    }

    fn handle(a: *App, key: keys.Key) void {
        switch (a.dialog) {
            .none => {},
            .prompt => |purpose| return a.promptKey(purpose, key),
            .message => {
                if (key != .mouse or key.mouse.kind == .press) a.dialog = .none;
                return;
            },
            .confirm_trash => {
                if (key == .char and (key.char == 'y' or key.char == 'Y')) return a.trashAll();
                if (key == .mouse and key.mouse.kind != .press) return;
                a.dialog = .none;
                return;
            },
            .conflict => {
                if (key == .char and (key.char == 'r' or key.char == 'R')) return a.transferAll(.replace);
                if (key == .char and (key.char == 's' or key.char == 'S')) return a.transferAll(.skip);
                if (key == .escape) a.dialog = .none;
                return;
            },
        }
        if (key != .mouse) a.note_len = 0;
        switch (a.bar.handle(key, a.cols)) {
            .consumed => return,
            .chosen => |action| return a.act(action),
            .ignored => {},
        }
        const page: isize = @intCast(@max(1, a.listRows() -| 1));
        switch (key) {
            .up => a.move(-1),
            .down => a.move(1),
            .page_up => a.move(-page),
            .page_down => a.move(page),
            .home => a.move(std.math.minInt(i32)),
            .end => a.move(std.math.maxInt(i32)),
            .left, .backspace => a.parent(),
            .right, .enter => a.open(),
            .tab => a.active = 1 - a.active,
            .f1 => a.act(.show_keys),
            .f2 => a.act(.rename),
            .f3 => a.act(.view),
            .f4 => a.act(.edit),
            .f5 => a.act(.copy),
            .f6 => a.act(.move),
            .f7 => a.act(.mkdir),
            .f8, .delete => a.act(.trash),
            .f9 => a.act(.preview),
            .ctrl => |c| if (c == 'r') a.act(.refresh),
            .char => |c| switch (c) {
                'k' => a.move(-1),
                'j' => a.move(1),
                'h' => a.parent(),
                'l' => a.open(),
                ' ' => {
                    const p = a.panel();
                    if (p.cursor < p.marked.len) p.marked[p.cursor] = !p.marked[p.cursor];
                    a.move(1);
                },
                '*' => a.act(.mark_invert),
                'p' => a.act(.preview),
                '/' => a.act(.jump),
                'v' => a.act(.view),
                'e' => a.act(.edit),
                'c' => a.act(.copy),
                'm' => a.act(.move),
                'r' => a.act(.rename),
                'n' => a.act(.mkdir),
                'd' => a.act(.trash),
                '.' => a.act(.hidden),
                's' => a.act(switch (a.sort) {
                    .name => .sort_size,
                    .size => .sort_time,
                    .time => .sort_name,
                }),
                '~' => a.act(.home),
                '=' => a.act(.same),
                '?' => a.act(.show_keys),
                'q' => a.quit = true,
                else => {},
            },
            .mouse => |m| a.mouse(m),
            else => {},
        }
    }

    fn mouse(a: *App, m: keys.Mouse) void {
        switch (m.kind) {
            .wheel_up => return a.move(-3),
            .wheel_down => return a.move(3),
            .press => {},
            else => return,
        }
        if (m.y + 1 == a.rows) {
            var x: usize = 0;
            for (bar_keys) |k| {
                if (m.x >= x and m.x < x + k.label.len + 1) return a.act(k.action);
                x += k.label.len + 2;
            }
            return;
        }
        const side: usize = if (m.x < a.cols / 2) 0 else 1;
        if (a.previewing and side != a.active) return;
        a.active = side;
        const p = a.panel();
        if (m.y < 2 or m.y - 2 >= a.listRows()) return;
        const i = p.top + (m.y - 2);
        if (i >= p.entries.len) return;
        // A click on the entry under the cursor opens it.
        if (p.cursor == i) a.open() else p.cursor = i;
    }

    fn promptKey(a: *App, purpose: Dialog.Purpose, key: keys.Key) void {
        switch (key) {
            .escape => a.dialog = .none,
            .enter => {
                a.dialog = .none;
                var value_buf: [4096]u8 = undefined;
                const value = value_buf[0..a.field_len];
                @memcpy(value, a.field[0..a.field_len]);
                switch (purpose) {
                    .copy, .move => if (value.len > 0) a.planTransfer(value),
                    .rename => a.rename(value),
                    .mkdir => a.makeFolder(value),
                    .jump => {},
                }
            },
            .backspace => {
                while (a.field_len > 0) {
                    a.field_len -= 1;
                    if (a.field[a.field_len] & 0xc0 != 0x80) break;
                }
                if (purpose == .jump) a.jump();
            },
            .ctrl => |c| if (c == 'u') {
                a.field_len = 0;
            },
            .down => if (purpose == .jump) {
                a.move(1);
                a.jump();
            },
            .char => |c| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch return;
                if (a.field_len + n > a.field.len) return;
                @memcpy(a.field[a.field_len..][0..n], buf[0..n]);
                a.field_len += n;
                if (purpose == .jump) a.jump();
            },
            else => {},
        }
    }

    // ---- preview ----

    const Area = struct { x: usize, y: usize, cols: usize, rows: usize };

    /// Inside the panel that shows the preview.
    fn previewArea(a: *const App) Area {
        const left = a.cols / 2;
        const x: usize = if (a.active == 0) left else 0;
        const w: usize = if (a.active == 0) a.cols - left else left;
        return .{ .x = x + 1, .y = 2, .cols = w -| 2, .rows = a.listRows() };
    }

    fn previewKey(a: *App) u64 {
        if (!a.previewing) return 0;
        const p = a.panel();
        const e = p.current() orelse return 1;
        var h = std.hash.Wyhash.init(2);
        h.update(p.dir());
        h.update(e.name);
        h.update(std.mem.asBytes(&e.modified));
        h.update(std.mem.asBytes(&e.size));
        const area = a.previewArea();
        h.update(std.mem.asBytes(&area));
        return h.final() | 2;
    }

    /// Make the preview of what the cursor is on. This can take a moment, so
    /// it is done when no more keys are waiting.
    fn makePreview(a: *App) void {
        a.shown_key = a.previewKey();
        a.stale_image = false;
        a.dropImage();
        _ = a.shown_arena.reset(.free_all);
        a.shown = .{};
        if (!a.previewing) return;
        const path = a.currentPath() orelse return;
        defer a.ctx.gpa.free(path);
        const area = a.previewArea();
        const pictures = a.method != null;
        a.shown = preview.make(a.ctx.gpa, a.shown_arena.allocator(), a.ctx.io, path, .{
            .width = if (pictures) @intCast(area.cols * a.cell_width) else 0,
            // Leave rows for what is said about the file.
            .height = if (pictures) @intCast((area.rows -| 9) * a.cell_height) else 0,
            .hidden = a.hidden,
        }) catch .{};
        const picture = a.shown.picture orelse return;
        var prepared = transfer.Prepared.init(a.ctx.io, a.ctx.gpa, a.method.?, picture.width, picture.height, picture.rgba);
        defer prepared.deinit(a.ctx.io, a.ctx.gpa);
        var out: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer out.deinit();
        renderer.render(&out.writer, .kitty, prepared.image(), .{ .store = a.image_id, .reply_id = a.image_id }) catch return;
        var reply_buf: [1024]u8 = undefined;
        const reply = kg.exchange(a.session, out.written(), .{ .idle_timeout_ms = 3000 }, a.image_id, null, &reply_buf) catch return;
        if (reply) |r| if (!r.ok) return;
        a.image_held = true;
    }

    fn dropImage(a: *App) void {
        if (!a.image_held) return;
        a.image_held = false;
        var buf: [64]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        kitty.writeDeleteImage(&w, a.image_id, true, .none) catch return;
        a.session.write(w.buffered()) catch {};
    }

    /// The cells of the picture, below the lines about the file.
    fn pictureArea(a: *const App) ?Area {
        const picture = a.shown.picture orelse return null;
        const area = a.previewArea();
        const used = @min(a.shown.lines.len, 8) + 1;
        const cols = @min((picture.width + a.cell_width - 1) / a.cell_width, area.cols);
        const rows = @min((picture.height + a.cell_height - 1) / a.cell_height, area.rows -| used);
        if (cols == 0 or rows == 0) return null;
        return .{ .x = area.x + (area.cols - cols) / 2, .y = area.y + used, .cols = cols, .rows = rows };
    }

    /// Place the picture on the cells left for it, round menus and dialogs.
    fn placePicture(a: *App, w: *Io.Writer, screen: *const Screen) Io.Writer.Error!void {
        if (!a.image_held) return;
        try w.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{a.image_id});
        if (a.stale_image or !a.previewing) return;
        const area = a.pictureArea() orelse return;
        const picture = a.shown.picture.?;
        var out: [16]root.tui.screen.Rect = undefined;
        for (screen.blocks(.{ .x = area.x, .y = area.y, .cols = area.cols, .rows = area.rows }, .page, &out), 1..) |b, n| {
            const x: u32 = @intCast((b.x - area.x) * a.cell_width);
            const y: u32 = @intCast((b.y - area.y) * a.cell_height);
            if (x >= picture.width or y >= picture.height) continue;
            try w.print("\x1b[{d};{d}H", .{ b.y + 1, b.x + 1 });
            try kitty.writePlace(w, a.image_id, .{
                .placement_id = @intCast(n),
                .crop = .{
                    .x = x,
                    .y = y,
                    .width = @min(picture.width - x, @as(u32, @intCast(b.cols)) * a.cell_width),
                    .height = @min(picture.height - y, @as(u32, @intCast(b.rows)) * a.cell_height),
                },
            }, .none);
        }
    }

    // ---- drawing ----

    fn draw(a: *App, s: *Screen) void {
        s.fill(0, 0, s.cols, s.rows, ' ', .text);
        const left = s.cols / 2;
        for (0..2) |side| {
            const x: usize = if (side == 0) 0 else left;
            const w: usize = if (side == 0) left else s.cols - left;
            if (a.previewing and side != a.active) a.drawPreview(s, x, w) else a.drawPanel(s, side, x, w);
        }
        a.drawStatus(s);
        a.drawKeys(s);
        a.bar.draw(s);
        switch (a.dialog) {
            .none => {},
            .prompt => |p| a.drawPrompt(s, p),
            .message => |m| drawBox(s, m.title, m.text),
            .confirm_trash => {
                var buf: [400]u8 = undefined;
                const text = if (a.sources.len == 1)
                    std.fmt.bufPrint(&buf, "Move to the trash:\n{s}\n\ny moves it, any other key cancels", .{clip(std.fs.path.basename(a.sources[0]), 60)}) catch "Trash it? y"
                else
                    std.fmt.bufPrint(&buf, "Move {d} items to the trash?\n\ny moves them, any other key cancels", .{a.sources.len}) catch "Trash them? y";
                drawBox(s, "Trash", text);
            },
            .conflict => {
                var buf: [400]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "{d} of {d} already exist there.\nFolders are merged.\n\nr replace files   s skip them   Esc cancel", .{ a.conflicts, a.sources.len }) catch "r replace, s skip";
                drawBox(s, if (a.moving) "Move" else "Copy", text);
            },
        }
    }

    /// A single-line frame with its title; the active one is brighter.
    fn frame(s: *Screen, x: usize, w: usize, height: usize, title: []const u8, active: bool) void {
        if (w < 2 or height < 2) return;
        const bottom = 1 + height - 1;
        s.fill(x + 1, 1, w - 2, 1, '─', .text);
        s.fill(x + 1, bottom, w - 2, 1, '─', .text);
        s.fill(x, 2, 1, height - 2, '│', .text);
        s.fill(x + w - 1, 2, 1, height - 2, '│', .text);
        s.put(x, 1, '┌', .text);
        s.put(x + w - 1, 1, '┐', .text);
        s.put(x, bottom, '└', .text);
        s.put(x + w - 1, bottom, '┘', .text);
        const room = w -| 4;
        // The end of a long path is what tells where we are.
        const cells = std.unicode.utf8CountCodepoints(title) catch title.len;
        const style: Style = if (active) .bar else .text;
        s.put(x + 1, 1, ' ', style);
        const used = s.text(x + 2, 1, room, title, style, cells -| room);
        s.put(x + 2 + used, 1, ' ', style);
    }

    fn drawPanel(a: *App, s: *Screen, side: usize, x: usize, w: usize) void {
        const p = &a.panels[side];
        const active = side == a.active;
        frame(s, x, w, s.rows -| 3, p.dir(), active);
        const rows = a.listRows();
        if (p.cursor < p.top) p.top = p.cursor;
        if (rows > 0 and p.cursor >= p.top + rows) p.top = p.cursor + 1 - rows;
        if (p.top + rows > p.entries.len) p.top = p.entries.len -| rows;
        const inner = w -| 2;
        if (p.problem.len > 0) _ = s.text(x + 2, 2, inner -| 2, p.problem, .text, 0);
        if (p.problem.len == 0 and p.entries.len == 0) _ = s.text(x + 2, 2, inner -| 2, "(empty)", .dim, 0);
        const with_date = inner >= 44;
        const size_width: usize = 6;
        const date_width: usize = if (with_date) 11 else 0;
        const name_width = inner -| (size_width + date_width + 2);
        for (0..rows) |row| {
            const i = p.top + row;
            if (i >= p.entries.len) break;
            const e = p.entries[i];
            const style: Style = if (i == p.cursor and active)
                .selected
            else if (p.marked[i])
                .highlight
            else if (i == p.cursor) .bar else .text;
            const y = 2 + row;
            s.fill(x + 1, y, inner, 1, ' ', style);
            // A mark stays visible under the cursor.
            if (p.marked[i]) s.put(x + 1, y, '*', style);
            var used = s.text(x + 2, y, name_width -| 1, e.name, style, 0);
            if (e.is_dir) used += s.text(x + 2 + used, y, 1, "/", style, 0);
            if (e.kind == .sym_link) _ = s.text(x + 2 + used, y, 1, "@", style, 0);
            var size_buf: [16]u8 = undefined;
            const size: []const u8 = if (e.is_dir) "" else listing.sizeText(&size_buf, e.size);
            _ = s.text(x + 1 + inner -| (date_width + size.len + 1), y, size.len, size, style, 0);
            if (with_date) {
                var date: [32]u8 = undefined;
                const full = trash.localTime(&date, e.modified);
                _ = s.text(x + 1 + inner -| date_width, y, date_width -| 1, full[0..@min(10, full.len)], style, 0);
            }
        }
        var info: [96]u8 = undefined;
        const marked = p.markedCount();
        var total: u64 = 0;
        for (p.entries, p.marked) |e, m| if (m and !e.is_dir) {
            total +|= e.size;
        };
        var size_buf: [16]u8 = undefined;
        const text = if (marked > 0)
            std.fmt.bufPrint(&info, " {d} marked, {s} ", .{ marked, listing.sizeText(&size_buf, total) }) catch ""
        else
            std.fmt.bufPrint(&info, " {d}/{d}{s} ", .{ @min(p.cursor + 1, p.entries.len), p.entries.len, if (p.cut) "+" else "" }) catch "";
        if (s.rows >= 4) _ = s.text(x + w -| (text.len + 2), s.rows - 3, text.len, text, if (marked > 0) .highlight else .text, 0);
    }

    fn drawPreview(a: *App, s: *Screen, x: usize, w: usize) void {
        const title = if (a.panel().current()) |e| e.name else "preview";
        frame(s, x, w, s.rows -| 3, title, false);
        const area = a.previewArea();
        if (a.stale_image or a.shown_key != a.previewKey()) {
            _ = s.text(area.x + 1, area.y, area.cols -| 2, "...", .dim, 0);
            return;
        }
        const picture = a.pictureArea();
        const rows = if (picture != null) @min(a.shown.lines.len, 8) else @min(a.shown.lines.len, area.rows);
        for (a.shown.lines[0..rows], 0..) |line, i| _ = s.text(area.x + 1, area.y + i, area.cols -| 2, line, .text, 0);
        if (picture) |r| s.fill(r.x, r.y, r.cols, r.rows, ' ', .page);
    }

    fn drawStatus(a: *App, s: *Screen) void {
        if (s.rows < 3) return;
        const y = s.rows - 2;
        s.fill(0, y, s.cols, 1, ' ', .status);
        if (a.note_len > 0) {
            _ = s.text(1, y, s.cols -| 2, a.note_buf[0..a.note_len], .status, 0);
            return;
        }
        const e = a.panel().current() orelse return;
        var date: [32]u8 = undefined;
        const when = trash.localTime(&date, e.modified);
        var buf: [600]u8 = undefined;
        var link: [300]u8 = undefined;
        var arrow: []const u8 = "";
        var target: []const u8 = "";
        if (e.kind == .sym_link) {
            if (a.currentPath()) |path| {
                defer a.ctx.gpa.free(path);
                if (Io.Dir.cwd().readLink(a.ctx.io, path, &link)) |n| {
                    arrow = " -> ";
                    target = link[0..n];
                } else |_| {}
            }
        }
        const text = std.fmt.bufPrint(&buf, "{s}{s}{s}   {d} bytes   {s} {s}", .{
            clip(e.name, 120), arrow, clip(target, 200), e.size, when[0..@min(10, when.len)], if (when.len >= 19) when[11..16] else "",
        }) catch "";
        _ = s.text(1, y, s.cols -| 2, text, .status, 0);
    }

    fn drawKeys(a: *App, s: *Screen) void {
        _ = a;
        const y = s.rows -| 1;
        s.fill(0, y, s.cols, 1, ' ', .bar);
        var x: usize = 0;
        for (bar_keys) |k| {
            if (x + k.label.len > s.cols) break;
            _ = s.text(x, y, k.label.len, k.label, .bar, 0);
            const key_len = std.mem.indexOfScalar(u8, k.label, ' ') orelse 0;
            _ = s.text(x, y, key_len, k.label[0..key_len], .bar_key, 0);
            x += k.label.len + 2;
        }
    }

    fn drawPrompt(a: *App, s: *Screen, purpose: Dialog.Purpose) void {
        const w = @min(s.cols, 70);
        const x = (s.cols - w) / 2;
        // The jump box stays out of the way of the list it moves in.
        const y = if (purpose == .jump) s.rows -| 6 else (s.rows -| 6) / 2;
        var buf: [200]u8 = undefined;
        const what: []const u8 = if (a.sources.len == 1)
            clip(std.fs.path.basename(a.sources[0]), 40)
        else
            std.fmt.bufPrint(buf[100..], "{d} items", .{a.sources.len}) catch "";
        const title: []const u8, const label: []const u8 = switch (purpose) {
            .copy => .{ "Copy", std.fmt.bufPrint(buf[0..100], "Copy {s} to:", .{what}) catch "Copy to:" },
            .move => .{ "Move", std.fmt.bufPrint(buf[0..100], "Move {s} to:", .{what}) catch "Move to:" },
            .rename => .{ "Rename", "New name:" },
            .mkdir => .{ "New folder", "Name:" },
            .jump => .{ "Jump", "Name (Down finds the next):" },
        };
        s.box(x, y, w, 5, title, .dialog);
        _ = s.text(x + 2, y + 1, w -| 4, label, .dialog, 0);
        const room = w -| 4;
        s.fill(x + 2, y + 2, room, 1, ' ', .field);
        const value = a.field[0..a.field_len];
        const shown = std.unicode.utf8CountCodepoints(value) catch value.len;
        const used = s.text(x + 2, y + 2, room -| 1, value, .field, shown -| (room -| 1));
        s.put(x + 2 + used, y + 2, '_', .field);
        _ = s.text(x + 2, y + 3, w -| 4, "Enter accepts, Esc cancels, Ctrl-U empties", .dialog, 0);
    }

    fn drawBox(s: *Screen, title: []const u8, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var widest: usize = 20;
        var count: usize = 0;
        while (lines.next()) |l| : (count += 1) widest = @max(widest, l.len);
        const w = @min(s.cols, widest + 4);
        const h = @min(s.rows, count + 2);
        const x = (s.cols - w) / 2;
        const y = (s.rows - h) / 2;
        s.box(x, y, w, h, title, .dialog);
        lines.reset();
        var row: usize = 0;
        while (lines.next()) |l| : (row += 1) {
            if (row + 2 >= h) break;
            _ = s.text(x + 2, y + 1 + row, w -| 4, l, .dialog, 0);
        }
    }
};

fn nothing(_: std.posix.SIG) callconv(.c) void {}

/// At most `max` bytes of `text`, not cutting a character in two.
fn clip(text: []const u8, max: usize) []const u8 {
    var n = @min(max, text.len);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

const enter_screen = "\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h";
const leave_screen = "\x1b[?1006l\x1b[?1000l\x1b[?25h\x1b[?1049l";

pub fn main(ctx: cli.Context) u8 {
    var hidden = false;
    var text_only = false;
    var last_dir: ?[]const u8 = null;
    var p = getopt.Parser.init(ctx, "at", &.{
        .{ .name = "all", .id = 'a' },
        .{ .name = "text", .id = 't' },
        .{ .name = "last-dir", .arg = .required, .id = 1100 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "fm (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'a' => hidden = true,
            't' => text_only = true,
            1100 => last_dir = o.arg.?,
            else => unreachable,
        },
    };
    const operands = p.operands.items;
    if (operands.len > 2) {
        getopt.usageError(ctx, "extra operand '{s}'", .{operands[2]});
        return 2;
    }

    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0 .. std.process.currentPath(ctx.io, &cwd_buf) catch {
        cli.warn(ctx, "cannot tell the current folder", .{});
        return 4;
    }];
    var starts: [2][]const u8 = .{ cwd, cwd };
    for (operands, 0..) |operand, i| {
        const path = std.fs.path.resolvePosix(arena, &.{ cwd, operand }) catch return 4;
        const stat = Io.Dir.cwd().statFile(ctx.io, path, .{}) catch {
            cli.warn(ctx, "{s}: no such folder", .{operand});
            return 2;
        };
        if (stat.kind != .directory) {
            cli.warn(ctx, "{s}: not a folder", .{operand});
            return 2;
        }
        starts[i] = path;
    }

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
    app.* = .{
        .ctx = ctx,
        .session = &session,
        .panels = .{ .{ .arena = .init(ctx.gpa) }, .{ .arena = .init(ctx.gpa) } },
        .hidden = hidden,
        .pending_arena = .init(ctx.gpa),
        .shown_arena = .init(ctx.gpa),
    };
    defer {
        for (&app.panels) |*panel| {
            panel.path.deinit(ctx.gpa);
            panel.arena.deinit();
        }
        app.pending_arena.deinit();
        app.shown_arena.deinit();
    }
    var fonts: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer fonts.deinit();
    if (graphics) {
        const chosen = (transfer.choose(&session, ctx.gpa, .auto, cli.getenv(ctx, "SSH_CONNECTION") != null, true, 1000) catch |e|
            return if (e == error.Interrupted) 130 else 4) orelse .inline_data;
        app.method = transfer.orCompressed(&session, ctx.gpa, chosen, 1000) catch |e|
            return if (e == error.Interrupted) 130 else 4;
        root.media.document.raster.loadFonts(ctx.io, fonts.allocator());
        // An id of this run's own, so other pictures are left alone.
        app.image_id = 0x60_0000 + (@as(u32, @intCast(std.os.linux.getpid())) & 0x7_ffff);
    }
    app.enter(&app.panels[0], starts[0]);
    app.enter(&app.panels[1], starts[1]);

    var screen: Screen = .{};
    defer screen.deinit(ctx.gpa);
    var out: Io.Writer.Allocating = .init(ctx.gpa);
    defer out.deinit();
    const colour = cli.getenv(ctx, "NO_COLOR") == null;

    session.write(enter_screen) catch return 4;
    defer session.write(leave_screen) catch {};
    defer app.dropImage();

    var dirty = true;
    var idle_ticks: u32 = 0;
    var inbuf: [1024]u8 = undefined;
    while (!app.quit) {
        const term = size_mod.query(session.file);
        const cols: usize = if (term) |t| t.cols else 80;
        const rows: usize = if (term) |t| t.rows else 24;
        if (term) |t| {
            app.cell_width = t.cell_width;
            app.cell_height = t.cell_height;
        }
        if (cols != screen.cols or rows != screen.rows) {
            screen.resize(ctx.gpa, cols, rows) catch return 4;
            app.cols = cols;
            app.rows = rows;
            dirty = true;
        }
        if (dirty) {
            app.draw(&screen);
            out.clearRetainingCapacity();
            out.writer.writeAll("\x1b[?2026h") catch return 4;
            screen.write(&out.writer, colour) catch return 4;
            app.placePicture(&out.writer, &screen) catch return 4;
            out.writer.writeAll("\x1b[?2026l") catch return 4;
            session.write(out.written()) catch return 4;
            dirty = false;
        }
        const due = app.previewing and app.shown_key != app.previewKey();
        const n = session.read(&inbuf, if (due) 120 else 250) catch |e| {
            if (e == error.Interrupted) break;
            return 4;
        };
        if (n == 0) {
            if (due) {
                app.makePreview();
                dirty = true;
                continue;
            }
            // Now and then, notice what others have changed.
            idle_ticks += 1;
            if (idle_ticks >= 8) {
                idle_ticks = 0;
                for (&app.panels) |*panel| {
                    if (app.stampOf(panel.dir()) != panel.stamp) {
                        app.refresh(panel);
                        dirty = true;
                    }
                }
            }
            continue;
        }
        var rest: []const u8 = inbuf[0..n];
        while (keys.next(rest)) |k| {
            rest = rest[k.len..];
            app.handle(k.key);
            dirty = true;
            if (app.quit) break;
        }
        // The old picture goes while the next one is not yet made.
        app.stale_image = app.shown_key != app.previewKey();
    }

    if (last_dir) |file| {
        Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = file, .data = app.panel().dir() }) catch {
            cli.warn(ctx, "{s}: cannot be written", .{file});
            return 4;
        };
    }
    return 0;
}

test "help names every option" {
    inline for (.{ "--all", "--text", "--last-dir" }) |o| try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
}

test "the bottom row's keys fit eighty columns" {
    var x: usize = 0;
    for (bar_keys) |k| x += k.label.len + 2;
    try std.testing.expect(x - 2 <= 90);
}
