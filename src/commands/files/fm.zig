// SPDX-License-Identifier: GPL-2.0-or-later
//! fm: a two-panel file manager. Arrows walk the tree (Left towards the root,
//! Right away from it), Tab changes panel, and the other panel can show a
//! preview of what the cursor is on.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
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
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Exit status: 0 success; 2 usage error; 4 terminal error.
    \\
    \\Examples:
    \\  fm ~/Pictures /media/backup
    \\
    \\See fm(1) in the manual (man fm).
    \\
;

const key_help =
    \\Up, Down         choose
    \\Left, Right      parent folder; enter folder or open file
    \\Tab              the other panel
    \\Space  *         mark; turn all marks round
    \\p                preview in the other panel
    \\/  g             jump to a name; go to a folder
    \\+  -             mark; unmark names matching a pattern
    \\!                a shell in this folder
    \\Ctrl-U           swap the panels
    \\F3 v  F4 e       view; edit
    \\F5 c  F6 m       copy; move
    \\F2 r  F7 n       rename; new folder
    \\F8 d Del         move to the trash
    \\y  P             copy the full path; quit and print it
    \\.  s             hidden files; sort order
    \\~  =             home; same folder in both panels
    \\F10              menus
    \\q                quit
;

const Action = enum { go_to, shell, swap, mark_pattern, unmark_pattern, view, edit, copy, move, rename, mkdir, trash, quit, preview, hidden, sort_name, sort_size, sort_time, refresh, jump, home, same, parent, mark_all, mark_invert, unmark, show_keys, about };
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
        .{ .label = "Shell here", .hint = "!", .action = .shell },
        .{ .label = "Quit", .hint = "q", .action = .quit },
    } },
    .{ .title = "Mark", .items = &.{
        .{ .label = "All", .action = .mark_all },
        .{ .label = "Invert", .hint = "*", .action = .mark_invert },
        .{ .label = "None", .action = .unmark },
        .{ .label = "By pattern...", .hint = "+", .action = .mark_pattern },
        .{ .label = "Unmark pattern...", .hint = "-", .action = .unmark_pattern },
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
        .{ .label = "Folder...", .hint = "g", .action = .go_to },
        .{ .label = "Swap panels", .hint = "Ctrl-U", .action = .swap },
    } },
    .{ .title = "Help", .items = &.{
        .{ .label = "Keys", .hint = "F1", .action = .show_keys },
        .{ .label = "About", .action = .about },
    } },
};

const bar_gap = 1;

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

    const Purpose = enum { copy, move, rename, mkdir, jump, go_to, mark_pattern, unmark_pattern };
};

const App = struct {
    ctx: cli.Context,
    session: *Session,
    panels: [2]Panel,
    paths: *root.files.actions.Actions,
    /// A rename or trashing was started in the full view, to return to.
    back_to_full: bool = false,
    active: usize = 0,
    hidden: bool = false,
    sort: listing.Sort = .name,
    previewing: bool = false,
    /// One file fills the screen, and the arrows go through the folder.
    full: bool = false,
    /// Keys that arrived while a picture was being sent.
    typed: kg.Typed = .{},

    bar: Menus = .{ .menus = &menus },
    dialog: Dialog = .none,
    field: [4096]u8 = undefined,
    field_len: usize = 0,
    /// The cursor in `field`, in bytes.
    field_at: usize = 0,
    /// The entry the cursor was on in each folder left, in `memory_arena`.
    memory_arena: std.heap.ArenaAllocator,
    memory: std.StringHashMapUnmanaged([]const u8) = .empty,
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
        if (p.markedCount() > 0) {
            var names: std.StringHashMapUnmanaged(void) = .empty;
            defer names.deinit(a.ctx.gpa);
            for (p.entries, p.marked) |e, m| if (m) names.put(a.ctx.gpa, e.name, {}) catch break;
            for (entries, marked) |e, *m| m.* = names.contains(e.name);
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

    /// Note where the cursor is, for the next visit to this folder.
    fn remember(a: *App, p: *const Panel) void {
        const e = p.current() orelse return;
        if (a.memory.count() >= 1000) {
            a.memory = .empty;
            _ = a.memory_arena.reset(.free_all);
        }
        const arena = a.memory_arena.allocator();
        const name = arena.dupe(u8, e.name) catch return;
        const slot = a.memory.getOrPut(arena, p.dir()) catch return;
        if (!slot.found_existing) slot.key_ptr.* = arena.dupe(u8, p.dir()) catch {
            _ = a.memory.remove(p.dir());
            return;
        };
        slot.value_ptr.* = name;
    }

    /// Show `path` (absolute) in a panel.
    fn enter(a: *App, p: *Panel, path: []const u8) void {
        a.remember(p);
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
        if (a.memory.get(p.dir())) |name| p.goTo(name);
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
    /// Copy the path of the file under the cursor, or leave and print it.
    fn pathAction(a: *App, command: root.files.actions.Command) void {
        const path = a.currentPath() orelse return;
        defer a.ctx.gpa.free(path);
        switch (a.paths.start(command, path)) {
            .quit => a.quit = true,
            .send => |bytes| a.session.write(bytes) catch {},
            else => {},
        }
        if (a.paths.status()) |said| a.note("{s}", .{said});
    }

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
        if (a.previewing or a.showsHere(path)) {
            a.full = true;
            return;
        }
        a.view(path);
    }

    /// A picture is shown in this program, where it can be gone past.
    fn showsHere(a: *App, path: []const u8) bool {
        if (a.method == null) return false;
        var head: [4096]u8 = undefined;
        const bytes = preview.readHead(a.ctx.io, path, &head) orelse return false;
        return preview.classify(std.fs.path.basename(path), bytes) == .image;
    }

    /// To the next file of the folder in that direction, passing folders.
    fn step(a: *App, by: isize) void {
        const p = a.panel();
        var i: isize = @intCast(p.cursor);
        while (true) {
            i += by;
            if (i < 0 or i >= p.entries.len) return;
            if (!p.entries[@intCast(i)].is_dir) break;
        }
        p.cursor = @intCast(i);
    }

    fn fullKey(a: *App, key: keys.Key) void {
        switch (key) {
            .up, .left, .page_up => a.step(-1),
            .down, .right, .page_down => a.step(1),
            .home => for (0..a.panel().entries.len) |_| a.step(-1),
            .end => for (0..a.panel().entries.len) |_| a.step(1),
            .escape, .backspace => a.full = false,
            .f2 => a.actFromFull(.rename),
            .f8, .delete => a.actFromFull(.trash),
            .enter => {
                const path = a.currentPath() orelse return;
                defer a.ctx.gpa.free(path);
                if (a.showsHere(path)) {
                    a.full = false;
                    return;
                }
                a.view(path);
                // The other program drew over the screen: make it again.
                a.shown_key = 0;
            },
            .char => |c| switch (c) {
                'k', 'h' => a.step(-1),
                'j', 'l', ' ' => a.step(1),
                'q' => a.full = false,
                'r' => a.actFromFull(.rename),
                'd' => a.actFromFull(.trash),
                'y' => a.pathAction(.copy_path),
                'P' => a.pathAction(.print_path),
                else => {},
            },
            .mouse => |m| switch (m.kind) {
                .wheel_up => a.step(-1),
                .wheel_down => a.step(1),
                else => {},
            },
            else => {},
        }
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
        a.runIn(argv, .inherit);
    }

    fn shell(a: *App) void {
        const name = cli.getenv(a.ctx, "SHELL") orelse "/bin/sh";
        a.runIn(&.{if (name.len > 0) name else "/bin/sh"}, .{ .path = a.panel().dir() });
    }

    fn runIn(a: *App, argv: []const []const u8, cwd: std.process.Child.Cwd) void {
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
        // The program is given the terminal itself, not fm's standard streams:
        // in `cp "$(fm)" ...` those lead into the capture, and what the program
        // shows would be taken for the answer.
        const tty = Io.Dir.openFileAbsolute(a.ctx.io, "/dev/tty", .{ .mode = .read_write }) catch null;
        defer if (tty) |t| t.close(a.ctx.io);
        const stream: std.process.SpawnOptions.StdIo = if (tty) |t| .{ .file = t } else .inherit;
        if (std.process.spawn(a.ctx.io, .{ .argv = argv, .cwd = cwd, .stdin = stream, .stdout = stream, .stderr = stream })) |spawned| {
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
        // What a viewer said as it failed would be lost behind this screen. A
        // shell ends with the status of its last command, which says nothing.
        if (failed and cwd == .inherit) {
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
        a.field_at = n;
    }

    /// The folder with a `/` after it, so that it is never taken for a file
    /// name should the folder be gone.
    fn setFolderField(a: *App, dir: []const u8) void {
        a.setField(dir);
        if (a.field_len > 0 and a.field_len < a.field.len and a.field[a.field_len - 1] != '/') {
            a.field[a.field_len] = '/';
            a.field_len += 1;
            a.field_at = a.field_len;
        }
    }

    fn askTransfer(a: *App, moving: bool) void {
        if (!a.gather()) return;
        a.moving = moving;
        a.setFolderField(a.other().dir());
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
            var name: [200]u8 = undefined;
            return a.message(if (a.moving) "Move" else "Copy", "No such folder:\n{s}", .{oneLine(&name, typed)});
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
                error.AccessDenied => "permission denied",
                error.ReadOnly => "the file system is read-only",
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
        ops.renameNoReplace(a.ctx.io, source, target) catch |e| return a.message("Rename", "{s}", .{ops.describe(e)});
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
                if (a.showsHere(path)) a.full = true else a.view(path);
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
                a.sources = &.{};
                a.setField("");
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
                a.setField("");
                a.dialog = .{ .prompt = .jump };
            },
            .go_to => {
                a.setFolderField(p.dir());
                a.dialog = .{ .prompt = .go_to };
            },
            .mark_pattern, .unmark_pattern => {
                a.setField("*");
                a.dialog = .{ .prompt = if (action == .mark_pattern) .mark_pattern else .unmark_pattern };
            },
            .shell => a.shell(),
            .swap => std.mem.swap(Panel, &a.panels[0], &a.panels[1]),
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
        a.handleKey(key);
        if (a.back_to_full and a.dialog == .none) {
            a.back_to_full = false;
            a.full = a.panel().current() != null;
            a.shown_key = 0;
        }
    }

    /// Leave the full view for a dialog about the file, and come back.
    fn actFromFull(a: *App, action: Action) void {
        a.full = false;
        a.back_to_full = true;
        a.act(action);
    }

    fn handleKey(a: *App, key: keys.Key) void {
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
        if (a.full) return a.fullKey(key);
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
            .escape => a.quit = true,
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
            .ctrl => |c| switch (c) {
                'r' => a.act(.refresh),
                'u' => a.act(.swap),
                else => {},
            },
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
                'y' => a.pathAction(.copy_path),
                'P' => a.pathAction(.print_path),
                'p' => a.act(.preview),
                '/' => a.act(.jump),
                'g' => a.act(.go_to),
                '!' => a.act(.shell),
                '+' => a.act(.mark_pattern),
                '-' => a.act(.unmark_pattern),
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
                x += k.label.len + bar_gap;
            }
            return;
        }
        const side: usize = if (m.x < a.cols / 2) 0 else 1;
        if (a.previewing and side != a.active) return;
        const was_active = a.active == side;
        a.active = side;
        const p = a.panel();
        if (m.y < 2 or m.y - 2 >= a.listRows()) return;
        const i = p.top + (m.y - 2);
        if (i >= p.entries.len) return;
        // A click on the entry under the cursor opens it.
        if (p.cursor == i and was_active) a.open() else p.cursor = i;
    }

    /// Where the character before `at` begins.
    fn previous(a: *const App, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (a.field[i] & 0xc0 != 0x80) break;
        }
        return i;
    }

    /// Where the character at `at` ends.
    fn following(a: *const App, at: usize) usize {
        if (at >= a.field_len) return a.field_len;
        var i = at + 1;
        while (i < a.field_len and a.field[i] & 0xc0 == 0x80) i += 1;
        return i;
    }

    fn erase(a: *App, from: usize, to: usize) void {
        std.mem.copyForwards(u8, a.field[from..], a.field[to..a.field_len]);
        a.field_len -= to - from;
        a.field_at = from;
    }

    fn insert(a: *App, bytes: []const u8) void {
        if (a.field_len + bytes.len > a.field.len) return;
        std.mem.copyBackwards(u8, a.field[a.field_at + bytes.len ..], a.field[a.field_at..a.field_len]);
        @memcpy(a.field[a.field_at..][0..bytes.len], bytes);
        a.field_len += bytes.len;
        a.field_at += bytes.len;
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
                    .go_to => a.goToFolder(value),
                    .mark_pattern, .unmark_pattern => a.markPattern(value, purpose == .mark_pattern),
                }
            },
            .left => a.field_at = a.previous(a.field_at),
            .right => a.field_at = a.following(a.field_at),
            .home => a.field_at = 0,
            .end => a.field_at = a.field_len,
            .backspace => if (a.field_at > 0) {
                a.erase(a.previous(a.field_at), a.field_at);
                if (purpose == .jump) a.jump();
            },
            .delete => if (a.field_at < a.field_len) {
                a.erase(a.field_at, a.following(a.field_at));
                if (purpose == .jump) a.jump();
            },
            .ctrl => |c| if (c == 'u') a.setField(""),
            .down => if (purpose == .jump) {
                const p = a.panel();
                if (p.entries.len > 0) p.cursor = (p.cursor + 1) % p.entries.len;
                a.jump();
            },
            .char => |c| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch return;
                a.insert(buf[0..n]);
                if (purpose == .jump) a.jump();
            },
            else => {},
        }
    }

    fn goToFolder(a: *App, value: []const u8) void {
        if (value.len == 0) return;
        var arena: std.heap.ArenaAllocator = .init(a.ctx.gpa);
        defer arena.deinit();
        const path = a.resolve(arena.allocator(), value) orelse return;
        const stat = Io.Dir.cwd().statFile(a.ctx.io, path, .{}) catch null;
        if (stat == null or stat.?.kind != .directory) {
            var name: [200]u8 = undefined;
            return a.message("Go to", "No such folder:\n{s}", .{oneLine(&name, path)});
        }
        a.enter(a.panel(), path);
    }

    fn markPattern(a: *App, pattern: []const u8, on: bool) void {
        const p = a.panel();
        var n: usize = 0;
        for (p.entries, p.marked) |e, *m| if (glob(pattern, e.name)) {
            m.* = on;
            n += 1;
        };
        a.note("{d} {s}", .{ n, if (on) "marked" else "unmarked" });
    }

    // ---- preview ----

    const Area = struct { x: usize, y: usize, cols: usize, rows: usize };

    /// Inside the panel that shows the preview.
    fn previewArea(a: *const App) Area {
        if (a.full) return .{ .x = 0, .y = 0, .cols = a.cols, .rows = a.rows -| 1 };
        const left = a.cols / 2;
        const x: usize = if (a.active == 0) left else 0;
        const w: usize = if (a.active == 0) a.cols - left else left;
        return .{ .x = x + 1, .y = 2, .cols = w -| 2, .rows = a.listRows() };
    }

    fn previewKey(a: *App) u64 {
        if (!a.previewing and !a.full) return 0;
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
        if (!a.previewing and !a.full) return;
        const path = a.currentPath() orelse return;
        defer a.ctx.gpa.free(path);
        const area = a.previewArea();
        const pictures = a.method != null;
        a.shown = preview.make(a.ctx.gpa, a.shown_arena.allocator(), a.ctx.io, path, .{
            .width = if (pictures) @intCast(area.cols * a.cell_width) else 0,
            // Leave rows for what is said about the file.
            .height = if (pictures) @intCast((area.rows -| @as(usize, if (a.full) 0 else 9)) * a.cell_height) else 0,
            .hidden = a.hidden,
        }) catch .{};
        const picture = a.shown.picture orelse return;
        // Sent as whole cells: what a cell is not covered by would show the
        // terminal's own background around the picture.
        const padded = root.media.document.raster.padToCells(a.ctx.gpa, picture.rgba, picture.width, picture.height, a.cell_width, a.cell_height) catch null;
        defer if (padded) |p| if (p.rgba) |b| a.ctx.gpa.free(b);
        var prepared = if (padded) |p|
            transfer.Prepared.init(a.ctx.io, a.ctx.gpa, a.method.?, p.width, p.height, p.rgba orelse picture.rgba)
        else
            transfer.Prepared.init(a.ctx.io, a.ctx.gpa, a.method.?, picture.width, picture.height, picture.rgba);
        defer prepared.deinit(a.ctx.io, a.ctx.gpa);
        var out: Io.Writer.Allocating = .init(a.ctx.gpa);
        defer out.deinit();
        renderer.render(&out.writer, .kitty, prepared.image(), .{ .store = a.image_id, .reply_id = a.image_id }) catch return;
        var reply_buf: [1024]u8 = undefined;
        const reply = kg.exchangeKeeping(a.session, out.written(), .{ .idle_timeout_ms = 3000 }, a.image_id, null, &reply_buf, &a.typed) catch return;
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
        const used = if (a.full) 0 else @min(a.shown.lines.len, 8) + 1;
        const cols = @min((picture.width + a.cell_width - 1) / a.cell_width, area.cols);
        const rows = @min((picture.height + a.cell_height - 1) / a.cell_height, area.rows -| used);
        if (cols == 0 or rows == 0) return null;
        const down = if (a.full) (area.rows - rows) / 2 else used;
        return .{ .x = area.x + (area.cols - cols) / 2, .y = area.y + down, .cols = cols, .rows = rows };
    }

    /// Place the picture on the cells left for it, round menus and dialogs.
    fn placePicture(a: *App, w: *Io.Writer, screen: *const Screen) Io.Writer.Error!void {
        if (!a.image_held) return;
        try w.print("\x1b_Ga=d,d=i,i={d},q=2\x1b\\", .{a.image_id});
        if (a.stale_image or (!a.previewing and !a.full)) return;
        const area = a.pictureArea() orelse return;
        const picture = a.shown.picture.?;
        // As it was sent, in whole cells.
        const pic_w = (picture.width + a.cell_width - 1) / a.cell_width * a.cell_width;
        const pic_h = (picture.height + a.cell_height - 1) / a.cell_height * a.cell_height;
        var out: [16]root.tui.screen.Rect = undefined;
        for (screen.blocks(.{ .x = area.x, .y = area.y, .cols = area.cols, .rows = area.rows }, .page, &out), 1..) |b, n| {
            const x: u32 = @intCast((b.x - area.x) * a.cell_width);
            const y: u32 = @intCast((b.y - area.y) * a.cell_height);
            if (x >= pic_w or y >= pic_h) continue;
            try w.print("\x1b[{d};{d}H", .{ b.y + 1, b.x + 1 });
            try kitty.writePlace(w, a.image_id, .{
                .placement_id = @intCast(n),
                .crop = .{
                    .x = x,
                    .y = y,
                    .width = @min(pic_w - x, @as(u32, @intCast(b.cols)) * a.cell_width),
                    .height = @min(pic_h - y, @as(u32, @intCast(b.rows)) * a.cell_height),
                },
            }, .none);
        }
    }

    // ---- drawing ----

    fn draw(a: *App, s: *Screen) void {
        s.fill(0, 0, s.cols, s.rows, ' ', .text);
        if (a.full) return a.drawFull(s);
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
                var buf: [600]u8 = undefined;
                var name: [300]u8 = undefined;
                const text = if (a.sources.len == 1)
                    std.fmt.bufPrint(&buf, "Move to the trash:\n{s}\n\ny moves it, any other key cancels", .{oneLine(&name, std.fs.path.basename(a.sources[0]))}) catch "Trash it? y"
                else
                    std.fmt.bufPrint(&buf, "Move {d} items to the trash?\n\ny moves them, any other key cancels", .{a.sources.len}) catch "Trash them? y";
                drawBox(s, "Trash", text);
            },
            .conflict => {
                var buf: [800]u8 = undefined;
                var w: Io.Writer = .fixed(&buf);
                a.describeConflicts(&w) catch {};
                drawBox(s, if (a.moving) "Move" else "Copy", w.buffered());
            },
        }
    }

    /// What is already at the destination, by name, and the choice.
    fn describeConflicts(a: *App, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{d} of {d} already exist there:\n", .{ a.conflicts, a.sources.len });
        var shown: usize = 0;
        for (a.targets) |target| {
            _ = Io.Dir.cwd().statFile(a.ctx.io, target, .{ .follow_symlinks = false }) catch continue;
            if (shown == 4) {
                try w.print("  and {d} more\n", .{a.conflicts - shown});
                break;
            }
            var name: [100]u8 = undefined;
            try w.print("  {s}\n", .{oneLine(&name, std.fs.path.basename(target))});
            shown += 1;
        }
        try w.writeAll("Folders are merged.\n\nr replace files   s skip them   Esc cancel");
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
            var used = drawName(s, x + 2, y, name_width -| 1, e.name, style);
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
        // Something to look at where there is nothing to show.
        if (picture == null and (a.shown.kind == .other or a.shown.kind == .special))
            a.drawIcon(s, area.x + area.cols / 2 -| 5, area.y + rows + 1);
    }

    fn drawFull(a: *App, s: *Screen) void {
        if (s.rows < 3) return;
        const area = a.previewArea();
        if (a.stale_image or a.shown_key != a.previewKey()) {
            _ = s.text(area.cols / 2 -| 1, area.rows / 2, 3, "...", .dim, 0);
        } else if (a.pictureArea()) |r| {
            s.fill(r.x, r.y, r.cols, r.rows, ' ', .page);
        } else if (a.shown.kind == .text) {
            for (a.shown.lines[0..@min(a.shown.lines.len, area.rows)], 0..) |line, i| _ = s.text(1, i, s.cols -| 2, line, .text, 0);
        } else {
            const top = area.rows / 2 -| 6;
            a.drawIcon(s, s.cols / 2 -| 5, top);
            for (a.shown.lines[0..@min(a.shown.lines.len, area.rows -| (top + 8))], 0..) |line, i|
                _ = s.text(s.cols / 2 -| 16, top + 8 + i, s.cols -| 2, line, .text, 0);
        }

        const y = s.rows - 1;
        s.fill(0, y, s.cols, 1, ' ', .status);
        if (a.note_len > 0) {
            _ = s.text(1, y, s.cols -| 2, a.note_buf[0..a.note_len], .status, 0);
            return;
        }
        const p = a.panel();
        const e = p.current() orelse return;
        var number: usize = 0;
        var total: usize = 0;
        for (p.entries, 0..) |entry, i| {
            if (entry.is_dir) continue;
            total += 1;
            if (i <= p.cursor) number += 1;
        }
        var buf: [400]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}/{d}  {s}", .{ number, total, clip(e.name, 200) }) catch "";
        const used = s.text(1, y, s.cols -| 2, text, .status, 0);
        const help = "Arrows other files   Enter open   Esc back";
        if (s.cols > used + help.len + 4) _ = s.text(s.cols - help.len - 1, y, help.len, help, .status, 0);
    }

    /// A sheet of paper with a turned corner, named by the file's extension.
    fn drawIcon(a: *App, s: *Screen, x: usize, y: usize) void {
        const e = a.panel().current() orelse return;
        const extension = std.fs.path.extension(e.name);
        var label: [6]u8 = @splat(' ');
        const word: []const u8 = if (extension.len > 1 and extension.len <= 7) extension[1..] else "FILE";
        const at = (label.len - word.len) / 2;
        for (word, 0..) |c, i| label[at + i] = if (c < 0x80 and std.ascii.isPrint(c)) std.ascii.toUpper(c) else '?';
        var middle: [32]u8 = undefined;
        const named = std.fmt.bufPrint(&middle, "│ {s}│", .{label}) catch return;
        const lines = [_][]const u8{ "┌──────┐", "│      └┐", "│       │", named, "│       │", "└───────┘" };
        for (lines, 0..) |line, row| {
            if (y + row + 1 < s.rows) _ = s.text(x, y + row, 10, line, .text, 0);
        }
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
            x += k.label.len + bar_gap;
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
            .go_to => .{ "Go to", "Folder:" },
            .mark_pattern => .{ "Mark", "Names matching (* and ?):" },
            .unmark_pattern => .{ "Unmark", "Names matching (* and ?):" },
        };
        s.box(x, y, w, 5, title, .dialog);
        _ = s.text(x + 2, y + 1, w -| 4, label, .dialog, 0);
        const room = w -| 4;
        s.fill(x + 2, y + 2, room, 1, ' ', .field);
        const value = a.field[0..a.field_len];
        const field = room -| 1;
        // Scroll so that the cursor stays in sight.
        const cursor = cellCount(value[0..a.field_at]);
        const skip = cursor -| field;
        _ = s.text(x + 2, y + 2, field, value, .field, skip);
        const under = if (a.field_at < a.field_len) value[a.field_at..a.following(a.field_at)] else "";
        if (under.len > 0)
            _ = s.text(x + 2 + cursor - skip, y + 2, 2, under, .selected, 0)
        else
            s.put(x + 2 + cursor - skip, y + 2, '_', .field);
        _ = s.text(x + 2, y + 3, w -| 4, "Enter accepts, Esc cancels, Ctrl-U empties", .dialog, 0);
    }

    /// A box around `text`, long lines folded so that nothing is cut off.
    fn drawBox(s: *Screen, title: []const u8, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var widest: usize = 20;
        while (lines.next()) |l| widest = @max(widest, cellCount(l));
        const w = @min(s.cols, widest + 4, 76);
        const room = @max(1, w -| 4);

        var count: usize = 0;
        lines.reset();
        while (lines.next()) |l| {
            var rest = l;
            while (true) {
                rest = rest[fold(rest, room)..];
                count += 1;
                if (rest.len == 0) break;
            }
        }
        const h = @min(s.rows, count + 2);
        const x = (s.cols - w) / 2;
        const y = (s.rows - h) / 2;
        s.box(x, y, w, h, title, .dialog);

        var row: usize = 0;
        lines.reset();
        while (lines.next()) |l| {
            var rest = l;
            while (true) {
                if (row + 2 >= h) return;
                const n = fold(rest, room);
                _ = s.text(x + 2, y + 1 + row, room, rest[0..n], .dialog, 0);
                rest = rest[n..];
                row += 1;
                if (rest.len == 0) break;
            }
        }
    }
};

/// Cells `text` takes on the screen.
fn cellCount(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const cp: u21 = if (i + len <= text.len) std.unicode.utf8Decode(text[i..][0..len]) catch '?' else '?';
        n += if (cp < 0x20) 1 else root.tui.screen.width(cp);
        i += len;
    }
    return n;
}

/// How many bytes of `line` go on one line of `room` cells: up to the last
/// space that fits, else as many characters as fit (at least one).
fn fold(line: []const u8, room: usize) usize {
    var i: usize = 0;
    var used: usize = 0;
    var space: usize = 0;
    while (i < line.len) {
        const len = @min(std.unicode.utf8ByteSequenceLength(line[i]) catch 1, line.len - i);
        used += cellCount(line[i..][0..len]);
        if (used > room and i > 0) return if (space > 0) space else i;
        i += len;
        if (line[i - 1] == ' ') space = i;
    }
    return line.len;
}

/// A name too long for its column loses its middle, keeping the start and the
/// extension.
fn drawName(s: *Screen, x: usize, y: usize, max: usize, name: []const u8, style: Style) usize {
    const total = cellCount(name);
    if (total <= max or max < 8) return s.text(x, y, max, name, style, 0);
    const extension = std.fs.path.extension(name).len;
    const tail = std.math.clamp(extension + 3, max / 3, max / 2);
    const head = s.text(x, y, max - tail - 1, name, style, 0);
    s.put(x + head, y, '…', style);
    return head + 1 + s.text(x + head + 1, y, tail, name, style, total - tail);
}

/// `text` cut to fit `buf`, with control characters made visible.
fn oneLine(buf: []u8, text: []const u8) []const u8 {
    const part = clip(text, buf.len);
    @memcpy(buf[0..part.len], part);
    return ops.printable(buf[0..part.len]);
}

/// Whether `name` matches `pattern`, where `*` stands for any run of bytes and
/// `?` for one character.
fn glob(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    // Where to go on from if the match after the last `*` fails.
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            resume_at = n;
        } else if (p < pattern.len and pattern[p] == '?') {
            p += 1;
            n += 1;
            while (n < name.len and name[n] & 0xc0 == 0x80) n += 1;
        } else if (p < pattern.len and pattern[p] == name[n]) {
            p += 1;
            n += 1;
        } else if (star) |at| {
            p = at + 1;
            resume_at += 1;
            n = resume_at;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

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
    var p = getopt.Parser.init(ctx, "hat", &.{
        .{ .name = "all", .id = 'a' },
        .{ .name = "text", .id = 't' },
        .{ .name = "last-dir", .arg = .required, .id = 1100 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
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
        safe_text.warn(ctx, "cannot tell the current folder", .{});
        return 4;
    }];
    var starts: [2][]const u8 = .{ cwd, cwd };
    for (operands, 0..) |operand, i| {
        const path = std.fs.path.resolvePosix(arena, &.{ cwd, operand }) catch return 4;
        const stat = Io.Dir.cwd().statFile(ctx.io, path, .{}) catch {
            safe_text.warn(ctx, "{s}: no such folder", .{operand});
            return 2;
        };
        if (stat.kind != .directory) {
            safe_text.warn(ctx, "{s}: not a folder", .{operand});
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

    var paths: root.files.actions.Actions = .{ .io = ctx.io, .gpa = ctx.gpa, .arena = ctx.gpa };
    // After the terminal is given back: defers run last first.
    defer paths.printPicked();
    var session = Session.open(ctx.io) catch {
        safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    defer session.close();

    const app = ctx.gpa.create(App) catch return 4;
    defer ctx.gpa.destroy(app);
    app.* = .{
        .ctx = ctx,
        .session = &session,
        .paths = &paths,
        .panels = .{ .{ .arena = .init(ctx.gpa) }, .{ .arena = .init(ctx.gpa) } },
        .hidden = hidden,
        .pending_arena = .init(ctx.gpa),
        .memory_arena = .init(ctx.gpa),
        .shown_arena = .init(ctx.gpa),
    };
    defer {
        for (&app.panels) |*panel| {
            panel.path.deinit(ctx.gpa);
            panel.arena.deinit();
        }
        app.pending_arena.deinit();
        app.memory_arena.deinit();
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
        const due = (app.previewing or app.full) and app.shown_key != app.previewKey();
        const n = session.read(&inbuf, if (due) 120 else 250) catch |e| {
            if (e == error.Interrupted) break;
            return 4;
        };
        if (n == 0) {
            if (due) {
                app.makePreview();
                // Keys pressed while the picture went out.
                var waiting: []const u8 = app.typed.buf[0..app.typed.len];
                while (keys.next(waiting)) |k| {
                    waiting = waiting[k.len..];
                    app.handle(k.key);
                }
                app.typed.len = 0;
                app.stale_image = app.shown_key != app.previewKey();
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
            safe_text.warn(ctx, "{s}: cannot be written", .{file});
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
    for (bar_keys) |k| x += k.label.len + bar_gap;
    try std.testing.expect(x - bar_gap <= 80);
}

test "patterns" {
    const t = std.testing;
    try t.expect(glob("*.jpg", "a.jpg"));
    try t.expect(glob("a*b*c", "axxbyybzc"));
    try t.expect(glob("?.txt", "é.txt"));
    try t.expect(glob("*", ""));
    try t.expect(!glob("*.jpg", "a.jpeg"));
    try t.expect(!glob("a?", "a"));
}

test "long lines fold at spaces" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 4), fold("one two", 5));
    try t.expectEqual(@as(usize, 5), fold("abcdefgh", 5));
    try t.expectEqual(@as(usize, 3), fold("abc", 5));
}
