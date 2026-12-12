// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What a viewer can do with the file it is showing: copy its path to the
//! clipboard, print the path after leaving, rename it, or move it to the
//! trash. One status line is all the room this needs: `status` says what to
//! put there, and while `busy` every key goes to `key`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ops = @import("ops.zig");
const trash = @import("trash.zig");
const clipboard = @import("../protocol/clipboard.zig");
const browse = @import("../media/video/browse.zig");

pub const Key = union(enum) {
    /// A byte of typed text.
    byte: u8,
    enter,
    escape,
    backspace,
    delete,
    left,
    right,
    home,
    end,
    other,
};

pub const Command = enum { copy_path, print_path, rename, trash };

/// What the viewer has to do after a command or a key.
pub const Result = union(enum) {
    /// Nothing but redraw.
    none,
    /// Leave; `printPicked` then writes the path.
    quit,
    /// Bytes to send to the terminal.
    send: []const u8,
    /// The file has this path now, from the allocator given to `init`.
    renamed: []const u8,
    /// The file is gone to the trash.
    trashed,
};

const max_name = 255;

pub const Actions = struct {
    io: Io,
    gpa: Allocator,
    /// Keeps new paths for as long as the viewer runs.
    arena: Allocator,
    /// For finding the trash.
    home: []const u8 = "",
    xdg_data_home: ?[]const u8 = null,

    mode: enum { idle, renaming, confirming } = .idle,
    /// The file a rename or a trashing is about.
    target: []const u8 = "",
    name: [max_name]u8 = undefined,
    len: usize = 0,
    at: usize = 0,
    message: [512]u8 = undefined,
    message_len: usize = 0,
    picked: [Io.Dir.max_path_bytes]u8 = undefined,
    picked_len: usize = 0,
    /// Say the message once more after leaving, on standard error.
    farewell: bool = false,
    out: [2 * Io.Dir.max_path_bytes]u8 = undefined,

    pub fn busy(a: *const Actions) bool {
        return a.mode != .idle;
    }

    /// What the status line should say instead of its usual text, if anything.
    pub fn status(a: *const Actions) ?[]const u8 {
        return if (a.message_len == 0) null else a.message[0..a.message_len];
    }

    /// A key was pressed that is none of ours: an old message goes.
    pub fn clear(a: *Actions) void {
        if (a.mode == .idle) a.message_len = 0;
    }

    fn say(a: *Actions, comptime fmt: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&a.message);
        w.print(fmt, args) catch {};
        a.message_len = w.end;
        a.message_len = ops.printable(a.message[0..a.message_len]).len;
    }

    fn full(a: *Actions, path: []const u8, buf: *[Io.Dir.max_path_bytes]u8) ?[]const u8 {
        // A bare name has no directory to resolve: give it one.
        var with_dir: [Io.Dir.max_path_bytes]u8 = undefined;
        const p = if (std.fs.path.dirname(path) != null) path else std.fmt.bufPrint(&with_dir, "./{s}", .{path}) catch return null;
        return ops.realName(a.io, buf, p);
    }

    pub fn start(a: *Actions, command: Command, path: []const u8) Result {
        a.mode = .idle;
        a.message_len = 0;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        switch (command) {
            .copy_path => {
                const real = a.full(path, &buf) orelse {
                    a.say("the path cannot be found", .{});
                    return .none;
                };
                var w: Io.Writer = .fixed(&a.out);
                clipboard.osc52Write(&w, .clipboard, real) catch return .none;
                a.say("copied: {s}", .{real});
                return .{ .send = w.buffered() };
            },
            .print_path => {
                const real = a.full(path, &buf) orelse {
                    a.say("the path cannot be found", .{});
                    return .none;
                };
                @memcpy(a.picked[0..real.len], real);
                a.picked_len = real.len;
                return .quit;
            },
            .rename => {
                const base = std.fs.path.basename(path);
                if (base.len > max_name) return .none;
                a.target = path;
                @memcpy(a.name[0..base.len], base);
                a.len = base.len;
                // Ready to change the name and keep the ending.
                a.at = base.len - std.fs.path.extension(base).len;
                a.mode = .renaming;
                a.showName();
                return .none;
            },
            .trash => {
                a.target = path;
                a.mode = .confirming;
                a.say("Move {s} to the trash? y does, any other key keeps it", .{std.fs.path.basename(path)});
                return .none;
            },
        }
    }

    fn showName(a: *Actions) void {
        a.say("Rename to: {s}|{s}", .{ a.name[0..a.at], a.name[a.at..a.len] });
    }

    /// Where the character before `i` starts.
    fn before(a: *const Actions, i: usize) usize {
        var n = i -| 1;
        while (n > 0 and a.name[n] & 0xc0 == 0x80) n -= 1;
        return n;
    }

    fn after(a: *const Actions, i: usize) usize {
        var n = @min(i + 1, a.len);
        while (n < a.len and a.name[n] & 0xc0 == 0x80) n += 1;
        return n;
    }

    fn erase(a: *Actions, from: usize, to: usize) void {
        std.mem.copyForwards(u8, a.name[from..], a.name[to..a.len]);
        a.len -= to - from;
        a.at = from;
    }

    /// A key in one of the list browsers, on the file at `path`. Null if it
    /// is not for us.
    pub fn browserKey(a: *Actions, k: browse.Key, path: ?[]const u8) ?Result {
        if (a.busy()) return a.key(switch (k) {
            .byte => |b| .{ .byte = b },
            .enter => .enter,
            .escape => .escape,
            .backspace => .backspace,
            .delete => .delete,
            .left => .left,
            .right => .right,
            .home => .home,
            .end => .end,
            else => .other,
        });
        a.clear();
        const command: Command = switch (k) {
            .byte => |b| switch (b) {
                'y' => .copy_path,
                'P' => .print_path,
                else => return null,
            },
            .f2 => .rename,
            .f8, .delete => .trash,
            else => return null,
        };
        return a.start(command, path orelse return null);
    }

    /// A key while `busy`.
    pub fn key(a: *Actions, k: Key) Result {
        switch (a.mode) {
            .idle => return .none,
            .confirming => {
                a.mode = .idle;
                a.message_len = 0;
                if (k == .byte and (k.byte == 'y' or k.byte == 'Y')) return a.moveToTrash();
                return .none;
            },
            .renaming => switch (k) {
                .escape => {
                    a.mode = .idle;
                    a.message_len = 0;
                    return .none;
                },
                .enter => return a.finishRename(),
                .backspace => if (a.at > 0) a.erase(a.before(a.at), a.at),
                .delete => if (a.at < a.len) a.erase(a.at, a.after(a.at)),
                .left => a.at = a.before(a.at),
                .right => a.at = a.after(a.at),
                .home => a.at = 0,
                .end => a.at = a.len,
                .byte => |b| if (b >= 0x20 and b != 0x7f and a.len < max_name) {
                    std.mem.copyBackwards(u8, a.name[a.at + 1 .. a.len + 1], a.name[a.at..a.len]);
                    a.name[a.at] = b;
                    a.len += 1;
                    a.at += 1;
                },
                .other => {},
            },
        }
        a.showName();
        return .none;
    }

    fn finishRename(a: *Actions) Result {
        a.mode = .idle;
        a.message_len = 0;
        const value = a.name[0..a.len];
        if (value.len == 0 or std.mem.eql(u8, value, std.fs.path.basename(a.target))) return .none;
        if (std.mem.indexOfScalar(u8, value, '/') != null or std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) {
            a.say("a name cannot be . or .. or hold a /", .{});
            return .none;
        }
        const target = if (std.fs.path.dirname(a.target)) |dir|
            std.fs.path.join(a.arena, &.{ dir, value }) catch return .none
        else
            a.arena.dupe(u8, value) catch return .none;
        // Never over another file.
        ops.renameNoReplace(a.io, a.target, target) catch |e| {
            a.say("not renamed: {s}", .{ops.describe(e)});
            return .none;
        };
        a.say("renamed to {s}", .{value});
        return .{ .renamed = target };
    }

    fn moveToTrash(a: *Actions) Result {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const real = a.full(a.target, &buf) orelse {
            a.say("the path cannot be found", .{});
            return .none;
        };
        trash.put(a.gpa, a.io, real, .{ .home = a.home, .xdg_data_home = a.xdg_data_home }) catch |e| {
            a.say("not moved: {s}", .{switch (e) {
                error.Protected => "it is the root, home or trash",
                error.NoTrash => "its disk has no trash that can be used",
                error.OutOfMemory => "out of memory",
                error.AccessDenied => "permission denied",
                error.ReadOnly => "the file system is read-only",
                error.Failed => "it could not be moved to the trash",
            }});
            return .none;
        };
        a.say("moved to the trash: {s}", .{std.fs.path.basename(a.target)});
        return .trashed;
    }

    /// Call once the terminal is given back: standard output is then free
    /// for the path that was asked for.
    pub fn printPicked(a: *const Actions) void {
        if (a.farewell and a.message_len > 0) {
            const err = Io.File.stderr();
            err.writeStreamingAll(a.io, a.message[0..a.message_len]) catch {};
            err.writeStreamingAll(a.io, "\n") catch {};
        }
        if (a.picked_len == 0) return;
        const out = Io.File.stdout();
        out.writeStreamingAll(a.io, a.picked[0..a.picked_len]) catch return;
        out.writeStreamingAll(a.io, "\n") catch {};
    }
};

test "renaming edits the name before the ending, by whole characters" {
    const t = std.testing;
    var a: Actions = .{ .io = t.io, .gpa = t.allocator, .arena = t.allocator };
    _ = a.start(.rename, "dir/ph\u{f6}to.png");
    try t.expect(a.busy());
    try t.expectEqualStrings("Rename to: ph\u{f6}to|.png", a.status().?);
    for (0..3) |_| _ = a.key(.backspace);
    try t.expectEqualStrings("Rename to: ph|.png", a.status().?);
    _ = a.key(.home);
    _ = a.key(.delete);
    _ = a.key(.{ .byte = 'P' });
    try t.expectEqualStrings("Rename to: P|h.png", a.status().?);
    _ = a.key(.escape);
    try t.expect(!a.busy() and a.status() == null);
}

test "trashing needs a y" {
    const t = std.testing;
    var a: Actions = .{ .io = t.io, .gpa = t.allocator, .arena = t.allocator };
    _ = a.start(.trash, "no/such/file");
    try t.expect(a.key(.{ .byte = 'n' }) == .none);
    try t.expect(!a.busy() and a.status() == null);
}

test "renaming and trashing do what they say and nothing else" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "A" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b", .data = "B" });
    const path = try std.fmt.allocPrint(a, "{s}/a", .{base});
    var actions: Actions = .{ .io = t.io, .gpa = t.allocator, .arena = a, .home = try std.fmt.allocPrint(a, "{s}/home", .{base}) };

    const rename = struct {
        fn to(x: *Actions, from: []const u8, name: []const u8) Result {
            _ = x.start(.rename, from);
            for (0..x.len) |_| _ = x.key(.delete);
            _ = x.key(.end);
            while (x.len > 0) _ = x.key(.backspace);
            for (name) |c| _ = x.key(.{ .byte = c });
            return x.key(.enter);
        }
    }.to;
    // Not over another file, not out of the folder. The folder `x` exists, so
    // only the check of the name stops "x/y", and a move out of the folder
    // would otherwise succeed.
    try tmp.dir.createDir(t.io, "x", .default_dir);
    try tmp.dir.createDir(t.io, "sub", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/d", .data = "D" });
    for ([_][]const u8{ "b", "x/y", "..", "." }) |bad| try t.expect(rename(&actions, path, bad) == .none);
    var got: [4]u8 = undefined;
    try t.expectEqualStrings("A", try tmp.dir.readFile(t.io, "a", &got));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "x/y", .{}));
    _ = rename(&actions, path, "x/y");
    try t.expectEqualStrings("a name cannot be . or .. or hold a /", actions.status().?);
    // From inside a folder, "../c" would put the file out of it.
    const inner = try std.fmt.allocPrint(a, "{s}/sub/d", .{base});
    try t.expect(rename(&actions, inner, "../c") == .none);
    try t.expectEqualStrings("D", try tmp.dir.readFile(t.io, "sub/d", &got));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "c", .{}));
    try t.expectEqualStrings("A", try tmp.dir.readFile(t.io, "a", &got));
    try t.expectEqualStrings("B", try tmp.dir.readFile(t.io, "b", &got));
    try t.expect(rename(&actions, path, "c") == .renamed);
    try t.expectEqualStrings("A", try tmp.dir.readFile(t.io, "c", &got));

    _ = actions.start(.trash, try std.fmt.allocPrint(a, "{s}/c", .{base}));
    try t.expect(actions.key(.{ .byte = 'y' }) == .trashed);
    try t.expectEqualStrings("A", try tmp.dir.readFile(t.io, "home/.local/share/Trash/files/c", &got));
}
