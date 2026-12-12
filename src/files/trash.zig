// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Moving files to the desktop's trash, as the freedesktop.org Trash
//! specification 1.0 lays it out, so that a desktop file manager can restore
//! them. Files on the home file system go to `$XDG_DATA_HOME/Trash`; others
//! to `.Trash-UID` at the top of their own file system. (The specification's
//! shared `.Trash` directory is not used.)

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ops = @import("ops.zig");

pub const Place = struct {
    home: []const u8,
    xdg_data_home: ?[]const u8 = null,
};

pub const Error = error{ OutOfMemory, Protected, Failed, NoTrash, AccessDenied, ReadOnly };

/// Move `path` (absolute) to the trash. Never removes anything.
pub fn put(gpa: Allocator, io: Io, path: []const u8, place: Place) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const real = ops.realName(io, &buf, path) orelse return error.Failed;

    const data = if (place.xdg_data_home) |d| (if (std.fs.path.isAbsolute(d)) d else null) else null;
    const home_trash = if (data) |d|
        try std.fs.path.join(arena, &.{ d, "Trash" })
    else
        try std.fs.path.join(arena, &.{ place.home, ".local/share/Trash" });
    // With HOME unset or relative this would be a folder in the current one.
    if (!std.fs.path.isAbsolute(home_trash)) return error.NoTrash;
    // Not the root or the home folder, nor anything that holds the trash or
    // is part of it.
    // Each of them also by the name a link leads to: the folder may be
    // reached either way.
    var home_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var trash_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var trash_full_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const guarded = [_][]const u8{
        place.home,
        ops.realName(io, &home_buf, place.home) orelse place.home,
    };
    const trashes = [_][]const u8{
        home_trash,
        ops.realName(io, &trash_buf, home_trash) orelse home_trash,
        if (Io.Dir.cwd().realPathFile(io, home_trash, &trash_full_buf)) |n| trash_full_buf[0..n] else |_| home_trash,
    };
    if (std.mem.eql(u8, real, "/")) return error.Protected;
    for (guarded) |h| if (within(h, real)) return error.Protected;
    for (trashes) |t| if (within(t, real) or within(real, t)) return error.Protected;

    if (try into(arena, io, home_trash, real, real)) return;
    // Another file system: its own trash, at its top.
    const mounts = readMounts(arena, io) orelse return error.NoTrash;
    const top = try mountOf(arena, mounts, real) orelse return error.NoTrash;
    const trash = try std.fmt.allocPrint(arena, "{s}/.Trash-{d}", .{ std.mem.trimEnd(u8, top, "/"), std.os.linux.getuid() });
    if (within(real, trash) or within(trash, real) or std.mem.eql(u8, real, top)) return error.Protected;
    // The top of a shared disk is writable by others, who could have put the
    // folder there first.
    try ownFolders(arena, trash, std.os.linux.getuid());
    const relative = std.mem.trimStart(u8, real[top.len..], "/");
    if (!try into(arena, io, trash, real, relative)) return error.NoTrash;
}

/// Refuse a trash that is not `uid`'s own: it, `files` and `info`, where they
/// exist, must be real folders owned by `uid` that others cannot write.
fn ownFolders(arena: Allocator, trash: []const u8, uid: u32) Error!void {
    const linux = std.os.linux;
    for ([_][]const u8{ "", "/files", "/info" }) |sub| {
        const path = try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ trash, sub }, 0);
        var st: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT => continue,
            else => return error.NoTrash,
        }
        if (!linux.S.ISDIR(st.mode) or st.uid != uid or st.mode & 0o002 != 0) return error.NoTrash;
    }
}

/// The mount table. Files under /proc say their size is 0, so it is read as a
/// stream until it ends.
fn readMounts(arena: Allocator, io: Io) ?[]const u8 {
    var file = Io.Dir.cwd().openFile(io, "/proc/self/mountinfo", .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(arena, .limited(4 << 20)) catch null;
}

/// Whether `inner` is `outer` or lies within it.
fn within(inner: []const u8, outer: []const u8) bool {
    if (!std.mem.startsWith(u8, inner, outer)) return false;
    return inner.len == outer.len or outer[outer.len - 1] == '/' or inner[outer.len] == '/';
}

fn failure(e: anyerror) Error {
    return switch (e) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.ReadOnlyFileSystem => error.ReadOnly,
        else => error.Failed,
    };
}

/// Put `real` into the trash directory, recording it as `recorded`. False if
/// that trash is on another file system; any other trouble is an error, so
/// that a file never lands in a different trash without a word.
fn into(arena: Allocator, io: Io, trash: []const u8, real: []const u8, recorded: []const u8) Error!bool {
    const cwd = Io.Dir.cwd();
    const files = try std.fs.path.join(arena, &.{ trash, "files" });
    const info = try std.fs.path.join(arena, &.{ trash, "info" });
    // Private to the user.
    for ([_][]const u8{ files, info }) |dir| {
        // A link to a directory will do: people move their trash that way.
        if (cwd.statFile(io, dir, .{})) |stat| {
            if (stat.kind != .directory) return error.Failed;
        } else |_| _ = cwd.createDirPathStatus(io, dir, .fromMode(0o700)) catch |e| return failure(e);
    }
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(arena, "[Trash Info]\nPath=");
    try encode(arena, &content, recorded);
    var date: [32]u8 = undefined;
    try content.print(arena, "\nDeletionDate={s}\n", .{localNow(io, &date)});

    const base = std.fs.path.basename(real);
    // Leave room for a number and ".trashinfo".
    const stem = base[0..@min(base.len, 200)];
    var n: u32 = 1;
    while (n < 10_000) : (n += 1) {
        const name = if (n == 1) stem else try std.fmt.allocPrint(arena, "{s}.{d}", .{ stem, n });
        const info_path = try std.fmt.allocPrint(arena, "{s}/{s}.trashinfo", .{ info, name });
        // Creating the record first, exclusively, claims the name.
        var record = cwd.createFile(io, info_path, .{ .exclusive = true }) catch |e| {
            if (e == error.PathAlreadyExists) continue;
            return failure(e);
        };
        record.writeStreamingAll(io, content.items) catch |e| {
            // Not left behind empty: it would hold the name and be no record.
            record.close(io);
            cwd.deleteFile(io, info_path) catch {};
            return failure(e);
        };
        record.close(io);
        const target = try std.fs.path.join(arena, &.{ files, name });
        ops.renameNoReplace(io, real, target) catch |e| {
            cwd.deleteFile(io, info_path) catch {};
            return switch (e) {
                error.PathAlreadyExists => continue,
                error.CrossDevice => false,
                error.AccessDenied, error.PermissionDenied => error.AccessDenied,
                error.ReadOnlyFileSystem => error.ReadOnly,
                else => error.Failed,
            };
        };
        return true;
    }
    return error.Failed;
}

/// Percent-encoding as in a URL, keeping the slashes.
fn encode(arena: Allocator, out: *std.ArrayList(u8), path: []const u8) Allocator.Error!void {
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~/", c) != null)
            try out.append(arena, c)
        else
            try out.print(arena, "%{X:0>2}", .{c});
    }
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(time: *const c_long, result: *Tm) ?*Tm;

/// `YYYY-MM-DDThh:mm:ss` in local time, as the specification asks.
pub fn localTime(buf: []u8, seconds: i64) []const u8 {
    const t: c_long = std.math.cast(c_long, seconds) orelse 0;
    var tm: Tm = undefined;
    if (localtime_r(&t, &tm) == null) return "1970-01-01T00:00:00";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(@max(0, tm.year + 1900))), @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)),
        @as(u32, @intCast(tm.hour)),                 @as(u32, @intCast(tm.min)),     @as(u32, @intCast(tm.sec)),
    }) catch "1970-01-01T00:00:00";
}

fn localNow(io: Io, buf: []u8) []const u8 {
    return localTime(buf, Io.Timestamp.now(io, .real).toSeconds());
}

/// The mount point that `path` lies on, from the text of
/// `/proc/self/mountinfo`, whose fifth field is the mount point with spaces
/// and the like written as `\ooo`.
fn mountOf(arena: Allocator, mounts: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    var best: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        for (0..4) |_| _ = fields.next();
        const raw = fields.next() orelse continue;
        var point: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '\\' and i + 3 < raw.len) {
                if (std.fmt.parseInt(u8, raw[i + 1 .. i + 4], 8)) |c| {
                    try point.append(arena, c);
                    i += 3;
                    continue;
                } else |_| {}
            }
            try point.append(arena, raw[i]);
        }
        if (point.items.len == 0 or !within(path, point.items)) continue;
        if (best == null or point.items.len >= best.?.len) best = point.items;
    }
    return best;
}

test "a file goes to the trash with a record of where it was" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = try arena.dupe(u8, buf[0..try tmp.dir.realPath(t.io, &buf)]);
    try tmp.dir.createDir(t.io, "home", .default_dir);
    const place: Place = .{ .home = try std.fs.path.join(arena, &.{ root, "home" }) };
    const victim = try std.fs.path.join(arena, &.{ root, "my file" });
    for (0..2) |_| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "my file", .data = "x" });
        try put(t.allocator, t.io, victim, place);
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "my file", .{}));
    _ = try tmp.dir.statFile(t.io, "home/.local/share/Trash/files/my file", .{});
    _ = try tmp.dir.statFile(t.io, "home/.local/share/Trash/files/my file.2", .{});
    var info: [512]u8 = undefined;
    const record = try tmp.dir.readFile(t.io, "home/.local/share/Trash/info/my file.trashinfo", &info);
    try t.expect(std.mem.startsWith(u8, record, "[Trash Info]\nPath=/"));
    try t.expect(std.mem.indexOf(u8, record, "/my%20file\nDeletionDate=2") != null);

    // The home folder, its parents and the trash itself stay.
    try t.expectError(error.Protected, put(t.allocator, t.io, place.home, place));
    try t.expectError(error.Protected, put(t.allocator, t.io, root, place));
    try t.expectError(error.Protected, put(t.allocator, t.io, try std.fs.path.join(arena, &.{ place.home, ".local" }), place));
}

test "the mount table can be read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const mounts = readMounts(arena.allocator(), std.testing.io).?;
    try std.testing.expect(try mountOf(arena.allocator(), mounts, "/proc/self") != null);
}

test "the mount a path is on" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const mounts = "1 0 8:1 / / rw - ext4 a rw\n2 1 8:2 / /media/my\\040disk rw - vfat b rw\n3 1 8:3 / /media/my rw - vfat c rw\n";
    try t.expectEqualStrings("/media/my disk", (try mountOf(arena.allocator(), mounts, "/media/my disk/x")).?);
    try t.expectEqualStrings("/", (try mountOf(arena.allocator(), mounts, "/media/myself")).?);
}

test "no home folder, no trash" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "victim", .data = "x" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.allocPrint(t.allocator, "{s}/victim", .{buf[0..try tmp.dir.realPath(t.io, &buf)]});
    defer t.allocator.free(path);
    for ([_][]const u8{ "", "relative" }) |home| {
        try t.expectError(error.NoTrash, put(t.allocator, t.io, path, .{ .home = home }));
    }
    _ = try tmp.dir.statFile(t.io, "victim", .{});
}

test "a trash reached through a link is used" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try tmp.dir.createDirPath(t.io, "elsewhere");
    try tmp.dir.createDirPath(t.io, "home/.local/share/Trash");
    try tmp.dir.symLink(t.io, "../../../../elsewhere", "home/.local/share/Trash/files", .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "victim", .data = "x" });
    try put(t.allocator, t.io, try std.fmt.allocPrint(a, "{s}/victim", .{base}), .{ .home = try std.fmt.allocPrint(a, "{s}/home", .{base}) });
    _ = try tmp.dir.statFile(t.io, "elsewhere/victim", .{});
}

test "a disk's trash must be the user's own" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const trash = try std.fmt.allocPrint(a, "{s}/trash", .{buf[0..try tmp.dir.realPath(t.io, &buf)]});
    const uid = std.os.linux.getuid();
    try ownFolders(a, trash, uid); // not made yet
    try tmp.dir.createDirPath(t.io, "trash/info");
    try ownFolders(a, trash, uid);
    try t.expectError(error.NoTrash, ownFolders(a, trash, uid + 1));
    try tmp.dir.setFilePermissions(t.io, "trash/info", .fromMode(0o777), .{});
    try t.expectError(error.NoTrash, ownFolders(a, trash, uid));
    try tmp.dir.setFilePermissions(t.io, "trash/info", .fromMode(0o700), .{});
    try tmp.dir.symLink(t.io, "info", "trash/files", .{});
    try t.expectError(error.NoTrash, ownFolders(a, trash, uid));
}

test "the deletion date has the form the specification asks for" {
    var buf: [32]u8 = undefined;
    // Mid-year and mid-month, so no time zone changes the date.
    const got = localTime(&buf, 1_750_000_000); // 2025-06-15
    try std.testing.expectEqual(19, got.len);
    try std.testing.expectEqualStrings("2025-06-1", got[0..9]);
    for ([_]struct { usize, u8 }{ .{ 10, 'T' }, .{ 13, ':' }, .{ 16, ':' } }) |c| try std.testing.expectEqual(c[1], got[c[0]]);
}
