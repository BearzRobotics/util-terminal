// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Copying and moving files and trees. Knows nothing about terminals.
//!
//! Rules that keep data safe:
//! - Nothing is replaced unless the caller asked for `.replace`, and a folder
//!   is never replaced by a file or the other way round.
//! - Symbolic links are copied as links; they are never followed, in the
//!   source or in the destination.
//! - A copied file appears under its name only when complete.
//! - A folder is not merged into one that holds it, and a link does not
//!   replace the file it leads to.
//! - A move across file systems removes a source only after it was copied,
//!   file by file, so that anything not copied stays.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const safe_text = @import("../safe_text.zig");

pub const Policy = enum { skip, replace };

/// What an operation did.
pub const Report = struct {
    done: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    bytes: u64 = 0,
    first_failure: [300]u8 = undefined,
    first_failure_len: usize = 0,

    pub fn failure(r: *const Report) []const u8 {
        return r.first_failure[0..r.first_failure_len];
    }

    pub fn fail(r: *Report, path: []const u8, why: []const u8) void {
        r.failed += 1;
        if (r.first_failure_len > 0) return;
        // The end of a long path is what identifies it.
        const tail = path[path.len -| 200..];
        const text = std.fmt.bufPrint(&r.first_failure, "{s}: {s}", .{ tail, why }) catch return;
        // A name may hold line breaks, which could pass for words of ours.
        r.first_failure_len = printable(text).len;
    }
};

/// Told how far things are; answering false stops the operation.
pub const Watcher = struct {
    context: *anyopaque,
    step: *const fn (context: *anyopaque, path: []const u8, report: *const Report) bool,
};

pub const Job = struct {
    io: Io,
    gpa: Allocator,
    policy: Policy = .skip,
    watcher: ?Watcher = null,
    report: Report = .{},
    /// How deep the folders copied so far lie inside one another.
    depth: u32 = 0,
    /// For tests: a move is never a rename, as between two file systems.
    never_rename: bool = false,

    pub const Error = error{ Cancelled, OutOfMemory };

    fn step(job: *Job, path: []const u8) Error!void {
        if (job.watcher) |w| if (!w.step(w.context, path, &job.report)) return error.Cancelled;
    }

    fn look(job: *Job, path: []const u8) ?Io.File.Stat {
        return Io.Dir.cwd().statFile(job.io, path, .{ .follow_symlinks = false }) catch null;
    }

    /// Copy `source` to `target`, both absolute.
    pub fn copy(job: *Job, source: []const u8, target: []const u8) Error!void {
        if (job.inside(source, target)) return job.report.fail(source, "cannot be copied onto or into itself");
        if (job.holds(target, source)) return job.report.fail(source, "cannot be merged into a folder that holds it");
        _ = try job.transfer(source, target, false);
    }

    /// Move `source` to `target`, both absolute.
    pub fn move(job: *Job, source: []const u8, target: []const u8) Error!void {
        if (job.inside(source, target)) return job.report.fail(source, "cannot be moved onto or into itself");
        if (job.holds(target, source)) return job.report.fail(source, "cannot be merged into a folder that holds it");
        _ = try job.transfer(source, target, true);
    }

    /// Whether both are folders and `source` lies within `target`: merging
    /// would write into the folders still being read.
    fn holds(job: *Job, target: []const u8, source: []const u8) bool {
        const from = job.look(source) orelse return false;
        const to = job.look(target) orelse return false;
        return from.kind == .directory and to.kind == .directory and job.inside(target, source);
    }

    /// Whether the link `source` leads to the file `target`. Replacing that
    /// file with the link would leave a link to itself and no contents.
    fn leadsTo(job: *Job, source: []const u8, target: []const u8) bool {
        var a_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var b_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().realPathFile(job.io, source, &a_buf) catch return false;
        const b = realName(job.io, &b_buf, target) orelse return false;
        return std.mem.eql(u8, a_buf[0..n], b);
    }

    /// Whether `target` is `source` or lies within it, following the links
    /// that lead to the directories.
    fn inside(job: *Job, source: []const u8, target: []const u8) bool {
        var a_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var b_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const a = realName(job.io, &a_buf, source) orelse return false;
        const b = realName(job.io, &b_buf, target) orelse return false;
        if (!std.mem.startsWith(u8, b, a)) return false;
        return b.len == a.len or b[a.len] == '/';
    }

    /// Copy or move one thing; true when all of it arrived (and, for a move,
    /// left).
    fn transfer(job: *Job, source: []const u8, target: []const u8, moving: bool) Error!bool {
        try job.step(source);
        const cwd = Io.Dir.cwd();
        const from = job.look(source) orelse {
            job.report.fail(source, "is no longer there");
            return false;
        };
        const to = job.look(target);
        if (to) |t| {
            if ((from.kind == .directory) != (t.kind == .directory)) {
                job.report.fail(target, "a folder and a file have the same name");
                return false;
            }
            if (from.kind != .directory and job.policy == .skip) {
                job.report.skipped += 1;
                return false;
            }
        }
        if (to) |t| if (from.kind == .sym_link and t.kind != .sym_link and job.leadsTo(source, target)) {
            job.report.fail(source, "is a link to the file it would replace");
            return false;
        };
        // Renaming one name of a file onto another succeeds and does nothing.
        if (moving and to != null and from.kind != .directory and sameFile(source, target)) {
            job.report.fail(source, "is the same file as the one it would replace");
            return false;
        }
        // Within one file system a move is a rename.
        if (moving and !job.never_rename and (to == null or from.kind != .directory)) {
            const renamed = if (to == null)
                renameNoReplace(job.io, source, target)
            else
                Io.Dir.rename(cwd, source, cwd, target, job.io);
            if (renamed) {
                job.report.done += 1;
                return true;
            } else |e| switch (e) {
                // Copy below, and then remove.
                error.CrossDevice, error.OperationUnsupported => {},
                else => {
                    job.report.fail(source, describe(e));
                    return false;
                },
            }
        }
        switch (from.kind) {
            .directory => return job.tree(source, target, from, to != null, moving),
            .file => job.file(source, target, from, to != null) catch |e| switch (e) {
                error.Cancelled => return error.Cancelled,
                else => {
                    job.report.fail(source, describe(e));
                    return false;
                },
            },
            .sym_link => job.link(source, target, from, to != null) catch |e| {
                job.report.fail(source, describe(e));
                return false;
            },
            else => {
                job.report.fail(source, "is a device, pipe or socket");
                return false;
            },
        }
        if (moving) cwd.deleteFile(job.io, source) catch |e| {
            job.report.fail(source, describe(e));
            return false;
        };
        job.report.done += 1;
        return true;
    }

    fn tree(job: *Job, source: []const u8, target: []const u8, from: Io.File.Stat, exists: bool, moving: bool) Error!bool {
        const cwd = Io.Dir.cwd();
        // Each level takes some of the stack: a tree deeper than any sensible
        // one is refused, not allowed to end the program.
        if (job.depth >= max_depth) {
            job.report.fail(source, "is nested too deeply");
            return false;
        }
        job.depth += 1;
        defer job.depth -= 1;
        // Private while it is being filled: the source may be.
        if (!exists) cwd.createDir(job.io, target, .fromMode(0o700)) catch |e| {
            job.report.fail(target, describe(e));
            return false;
        };
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| job.gpa.free(n);
            names.deinit(job.gpa);
        }
        var complete = true;
        // All the names first: moving changes the directory being read.
        list: {
            var dir = cwd.openDir(job.io, source, .{ .iterate = true, .follow_symlinks = false }) catch |e| {
                job.report.fail(source, describe(e));
                return false;
            };
            defer dir.close(job.io);
            var it = dir.iterate();
            while (true) {
                const next = it.next(job.io) catch |e| {
                    job.report.fail(source, describe(e));
                    complete = false;
                    break :list;
                } orelse break;
                const name = try job.gpa.dupe(u8, next.name);
                errdefer job.gpa.free(name);
                try names.append(job.gpa, name);
            }
        }
        for (names.items) |name| {
            const a = try std.fs.path.join(job.gpa, &.{ source, name });
            defer job.gpa.free(a);
            const b = try std.fs.path.join(job.gpa, &.{ target, name });
            defer job.gpa.free(b);
            if (!try job.transfer(a, b, moving)) complete = false;
        }
        // A new folder takes the old one's permissions (the setgid and sticky
        // bits may stay), once filled, and its time.
        if (!exists) {
            cwd.setFilePermissions(job.io, target, .fromMode(from.permissions.toMode() & 0o1777), .{}) catch {};
            cwd.setTimestamps(job.io, target, .{ .modify_timestamp = .{ .new = from.mtime } }) catch {};
        }
        if (moving and complete) cwd.deleteDir(job.io, source) catch |e| {
            job.report.fail(source, describe(e));
            return false;
        };
        return complete;
    }

    fn file(job: *Job, source: []const u8, target: []const u8, from: Io.File.Stat, replace: bool) !void {
        const cwd = Io.Dir.cwd();
        var in = try cwd.openFile(job.io, source, .{ .follow_symlinks = false });
        defer in.close(job.io);
        // Private until it has the source's permissions.
        var out = try cwd.createFileAtomic(job.io, target, .{ .replace = replace, .permissions = .fromMode(0o600) });
        defer out.deinit(job.io);
        const buf = try job.gpa.alloc(u8, 1 << 20);
        defer job.gpa.free(buf);
        var at: u64 = 0;
        while (true) {
            const n = try in.readPositionalAll(job.io, buf, at);
            if (n == 0) break;
            try out.file.writeStreamingAll(job.io, buf[0..n]);
            at += n;
            job.report.bytes += n;
            try job.step(source);
            if (n < buf.len) break;
        }
        // Not every file system keeps these; the contents matter most.
        // Not the setuid and setgid bits: the copy is its copier's, and must not
        // lend the copier's name to what another user made.
        out.file.setPermissions(job.io, .fromMode(from.permissions.toMode() & 0o777)) catch {};
        out.file.setTimestamps(job.io, .{ .modify_timestamp = .{ .new = from.mtime } }) catch {};
        if (replace) try out.replace(job.io) else try out.link(job.io);
    }

    fn link(job: *Job, source: []const u8, target: []const u8, from: Io.File.Stat, replace: bool) !void {
        const cwd = Io.Dir.cwd();
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const points_at = buf[0..try cwd.readLink(job.io, source, &buf)];
        if (!replace) {
            try cwd.symLink(job.io, points_at, target, .{});
        } else {
            // Made under a name of its own and renamed over the old file, which
            // so survives a link that cannot be made (FAT, a full disk).
            var name_buf: [Io.Dir.max_path_bytes]u8 = undefined;
            const dir = std.fs.path.dirname(target);
            const temporary = try std.fmt.bufPrint(&name_buf, "{s}{s}.fm-{d}-{d}.link", .{
                dir orelse "",                 if (dir != null) "/" else "",
                std.os.linux.getpid(), link_counter.fetchAdd(1, .monotonic),
            });
            cwd.deleteFile(job.io, temporary) catch {};
            try cwd.symLink(job.io, points_at, temporary, .{});
            Io.Dir.rename(cwd, temporary, cwd, target, job.io) catch |e| {
                cwd.deleteFile(job.io, temporary) catch {};
                return e;
            };
        }
        // The link's own time, not that of what it leads to.
        cwd.setTimestamps(job.io, target, .{ .follow_symlinks = false, .modify_timestamp = .{ .new = from.mtime } }) catch {};
    }
};

/// Deepest folder nesting that is copied.
const max_depth = 256;
var link_counter: std.atomic.Value(u32) = .init(0);

/// Rename `from` to `to`, which must not exist. File systems that cannot
/// refuse an existing name in the rename itself (NFS, some FUSE) are given
/// a check beforehand instead: a small window, but folders can be renamed
/// there, and a folder never replaces a non-empty one.
pub fn renameNoReplace(io: Io, from: []const u8, to: []const u8) !void {
    const cwd = Io.Dir.cwd();
    Io.Dir.renamePreserve(cwd, from, cwd, to, io) catch |e| switch (e) {
        error.PermissionDenied, error.AccessDenied, error.OperationUnsupported => {
            // The fall-back to a hard link (which a folder cannot have) failed.
            if (cwd.statFile(io, to, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |_| {}
            return Io.Dir.rename(cwd, from, cwd, to, io);
        },
        else => return e,
    };
}

/// Whether the two names are one file, not following a link at either.
fn sameFile(a: []const u8, b: []const u8) bool {
    const x = identity(a) orelse return false;
    const y = identity(b) orelse return false;
    return x.ino == y.ino and x.dev_major == y.dev_major and x.dev_minor == y.dev_minor;
}

fn identity(path: []const u8) ?std.os.linux.Statx {
    const linux = std.os.linux;
    var buf: [Io.Dir.max_path_bytes + 1]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null;
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, .{ .INO = true }, &st);
    return if (linux.errno(rc) == .SUCCESS) st else null;
}

/// The path with the links in its directory resolved; the last name itself is
/// not followed.
pub fn realName(io: Io, buf: *[Io.Dir.max_path_bytes]u8, path: []const u8) ?[]const u8 {
    const parent = std.fs.path.dirname(path) orelse return path;
    const base = std.fs.path.basename(path);
    var n = Io.Dir.cwd().realPathFile(io, parent, buf) catch return null;
    if (n + 1 + base.len > buf.len) return null;
    if (n == 0 or buf[n - 1] != '/') {
        buf[n] = '/';
        n += 1;
    }
    @memcpy(buf[n..][0..base.len], base);
    return buf[0 .. n + base.len];
}

/// Make `text` safe to show, in place: control characters (C0, DEL, C1) and
/// bytes that are not UTF-8 become `?`, so that a name shown in a message
/// stays on its line and sends no command to the terminal. A C1 character
/// takes two bytes and becomes one, so the result may be shorter: returns the
/// part of `text` that is left.
pub fn printable(text: []u8) []u8 {
    return safe_text.copy(text, text, .mark);
}

/// An error in words.
pub fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.FileNotFound => "no such file or folder",
        error.PathAlreadyExists => "already exists",
        error.NoSpaceLeft => "no space left",
        error.ReadOnlyFileSystem => "the file system is read-only",
        error.DirNotEmpty => "the folder is not empty",
        error.NameTooLong => "the name is too long",
        error.NotDir => "not a folder",
        error.IsDir => "is a folder",
        error.FileBusy => "is in use",
        error.CrossDevice => "is on another file system",
        else => @errorName(e),
    };
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init() !Fixture {
        const t = std.testing;
        var tmp = t.tmpDir(.{});
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = try arena.allocator().dupe(u8, buf[0..try tmp.dir.realPath(t.io, &buf)]);
        try tmp.dir.createDir(t.io, "src", .default_dir);
        try tmp.dir.createDir(t.io, "src/sub", .default_dir);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "src/a", .data = "new a" });
        try tmp.dir.writeFile(t.io, .{ .sub_path = "src/sub/b", .data = "b" });
        try tmp.dir.writeFile(t.io, .{ .sub_path = "secret", .data = "secret" });
        try tmp.dir.symLink(t.io, "../secret", "src/l", .{});
        return .{ .tmp = tmp, .arena = arena, .root = root };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn path(f: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(f.arena.allocator(), &.{ f.root, name });
    }

    fn expect(f: *Fixture, name: []const u8, data: []const u8) !void {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(data, try f.tmp.dir.readFile(std.testing.io, name, &buf));
    }
};

test "a tree is copied with its links as links; existing files are kept unless replacing" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    var job: Job = .{ .io = t.io, .gpa = t.allocator };
    try job.copy(try f.path("src"), try f.path("dst"));
    try t.expectEqual(@as(usize, 0), job.report.failed);
    try f.expect("dst/sub/b", "b");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("../secret", buf[0..try f.tmp.dir.readLink(t.io, "dst/l", &buf)]);

    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "dst/a", .data = "old a" });
    var keep: Job = .{ .io = t.io, .gpa = t.allocator };
    try keep.copy(try f.path("src"), try f.path("dst"));
    try f.expect("dst/a", "old a");
    try t.expectEqual(3, keep.report.skipped);
    var replace: Job = .{ .io = t.io, .gpa = t.allocator, .policy = .replace };
    try replace.copy(try f.path("src"), try f.path("dst"));
    try f.expect("dst/a", "new a");
    try f.expect("secret", "secret");
}

test "nothing goes into itself, and a folder does not replace a file" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    var job: Job = .{ .io = t.io, .gpa = t.allocator, .policy = .replace };
    try job.copy(try f.path("src"), try f.path("src/sub/again"));
    try job.move(try f.path("src"), try f.path("src"));
    // Also by way of a link to the folder.
    try f.tmp.dir.symLink(t.io, "src", "alias", .{});
    try job.copy(try f.path("src"), try f.path("alias/more"));
    try t.expectEqual(@as(usize, 3), job.report.failed);
    try job.copy(try f.path("src/sub"), try f.path("secret"));
    try f.expect("secret", "secret");
    try t.expectEqual(@as(usize, 4), job.report.failed);
}

test "moving merges folders and leaves behind what it skips" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDir(t.io, "dst", .default_dir);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "dst/a", .data = "old a" });
    var job: Job = .{ .io = t.io, .gpa = t.allocator };
    try job.move(try f.path("src"), try f.path("dst"));
    try f.expect("dst/a", "old a");
    try f.expect("dst/sub/b", "b");
    try f.expect("src/a", "new a");
    var replace: Job = .{ .io = t.io, .gpa = t.allocator, .policy = .replace };
    try replace.move(try f.path("src"), try f.path("dst"));
    try f.expect("dst/a", "new a");
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "src", .{}));
}

test "a move that cannot rename copies, and removes only what was copied" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.setTimestamps(t.io, "src/sub", .{ .modify_timestamp = .{ .new = .fromNanoseconds(981158400 * std.time.ns_per_s) } });
    var job: Job = .{ .io = t.io, .gpa = t.allocator, .never_rename = true };
    try job.move(try f.path("src"), try f.path("dst"));
    try t.expectEqual(@as(usize, 0), job.report.failed);
    try f.expect("dst/a", "new a");
    try f.expect("dst/sub/b", "b");
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "src", .{}));
    // The folder keeps its time.
    const st = try f.tmp.dir.statFile(t.io, "dst/sub", .{});
    try t.expectEqual(@as(i96, 981158400 * std.time.ns_per_s), st.mtime.nanoseconds);

    // One that cannot be read stays behind, and so does the folder around it.
    var g = try Fixture.init();
    defer g.deinit();
    try g.tmp.dir.setFilePermissions(t.io, "src/sub/b", .fromMode(0o000), .{});
    var partial: Job = .{ .io = t.io, .gpa = t.allocator, .never_rename = true };
    try partial.move(try g.path("src"), try g.path("dst"));
    if (std.os.linux.getuid() != 0) {
        try t.expect(partial.report.failed > 0);
        try g.tmp.dir.setFilePermissions(t.io, "src/sub/b", .fromMode(0o600), .{});
        try g.expect("src/sub/b", "b");
    }

    // Cancelled at once: nothing is removed.
    var h = try Fixture.init();
    defer h.deinit();
    const Stop = struct {
        fn step(_: *anyopaque, _: []const u8, _: *const Report) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    var stopped: Job = .{ .io = t.io, .gpa = t.allocator, .never_rename = true, .watcher = .{ .context = &dummy, .step = Stop.step } };
    try t.expectError(error.Cancelled, stopped.move(try h.path("src"), try h.path("dst")));
    try h.expect("src/a", "new a");
}

test "a copy does not keep setuid or setgid, and a replaced link survives a failed link" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.setFilePermissions(t.io, "src/a", .fromMode(0o6755), .{});
    var job: Job = .{ .io = t.io, .gpa = t.allocator };
    try job.copy(try f.path("src/a"), try f.path("copy"));
    const st = try f.tmp.dir.statFile(t.io, "copy", .{});
    try t.expectEqual(@as(std.posix.mode_t, 0o755), st.permissions.toMode() & 0o7777);
    // A link replaces a file in one step, with no stray temporary left.
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "dst-l", .data = "old" });
    var replace: Job = .{ .io = t.io, .gpa = t.allocator, .policy = .replace };
    try replace.copy(try f.path("src/l"), try f.path("dst-l"));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("../secret", buf[0..try f.tmp.dir.readLink(t.io, "dst-l", &buf)]);
    var dir = try f.tmp.dir.openDir(t.io, ".", .{ .iterate = true });
    defer dir.close(t.io);
    var it = dir.iterate();
    while (try it.next(t.io)) |e| try t.expect(std.mem.indexOf(u8, e.name, ".fm-") == null);
}

test "a link never replaces the file it leads to" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDir(t.io, "links", .default_dir);
    try f.tmp.dir.symLink(t.io, "../secret", "links/secret", .{});
    var job: Job = .{ .io = t.io, .gpa = t.allocator, .policy = .replace };
    try job.copy(try f.path("links/secret"), try f.path("secret"));
    try job.move(try f.path("links/secret"), try f.path("secret"));
    // Also when met while merging folders.
    try job.copy(try f.path("links"), try f.path("."));
    try t.expectEqual(@as(usize, 3), job.report.failed);
    try f.expect("secret", "secret");
}

test "a folder is not merged into one that holds it" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "x", "x/x", "x/x/x" }) |d| try f.tmp.dir.createDir(t.io, d, .default_dir);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "x/x/f", .data = "outer" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "x/x/x/f", .data = "deeper" });
    var job: Job = .{ .io = t.io, .gpa = t.allocator, .policy = .replace };
    try job.move(try f.path("x/x"), try f.path("x"));
    try job.copy(try f.path("x/x"), try f.path("x"));
    try t.expectEqual(@as(usize, 2), job.report.failed);
    try f.expect("x/x/f", "outer");
    try f.expect("x/x/x/f", "deeper");
}

test "a private folder stays private while it is copied" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.setFilePermissions(t.io, "src", .fromMode(0o700), .{});
    const Seen = struct {
        dir: Io.Dir,
        open: bool = false,
        fn step(context: *anyopaque, _: []const u8, _: *const Report) bool {
            const seen: *@This() = @ptrCast(@alignCast(context));
            const stat = seen.dir.statFile(std.testing.io, "dst", .{}) catch return true;
            if (stat.permissions.toMode() & 0o077 != 0) seen.open = true;
            return true;
        }
    };
    var seen: Seen = .{ .dir = f.tmp.dir };
    var job: Job = .{ .io = t.io, .gpa = t.allocator, .watcher = .{ .context = &seen, .step = Seen.step } };
    try job.copy(try f.path("src"), try f.path("dst"));
    try t.expect(!seen.open);
    try t.expectEqual(0o700, (try f.tmp.dir.statFile(t.io, "dst", .{})).permissions.toMode() & 0o777);
}

test "moving a file onto another name of itself is not reported as done" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.hardLink("src/a", f.tmp.dir, "twin", t.io, .{});
    var job: Job = .{ .io = t.io, .gpa = t.allocator, .policy = .replace };
    try job.move(try f.path("src/a"), try f.path("twin"));
    try t.expectEqual(0, job.report.done);
    try t.expectEqual(1, job.report.failed);
    try f.expect("src/a", "new a");
    try f.expect("twin", "new a");
}

test "a failure is one line" {
    var r: Report = .{};
    r.fail("a\nb\x1b", "no");
    try std.testing.expectEqualStrings("a?b?: no", r.failure());
}

test "a watcher can stop the work" {
    const t = std.testing;
    var f = try Fixture.init();
    defer f.deinit();
    var unused: u8 = 0;
    var job: Job = .{ .io = t.io, .gpa = t.allocator, .watcher = .{ .context = &unused, .step = struct {
        fn no(_: *anyopaque, _: []const u8, _: *const Report) bool {
            return false;
        }
    }.no } };
    try t.expectError(error.Cancelled, job.copy(try f.path("src"), try f.path("dst")));
}

test "printable: hostile names are cleaned in place, C1 and bad bytes included" {
    for (safe_text.hostile) |c| {
        var buf: [128]u8 = undefined;
        @memcpy(buf[0..c.in.len], c.in);
        try std.testing.expectEqualStrings(c.out, printable(buf[0..c.in.len]));
    }
    var r: Report = .{};
    r.fail("a\u{9b}31m\x9d0;x", "no");
    try std.testing.expectEqualStrings("a?31m?0;x: no", r.failure());
}
