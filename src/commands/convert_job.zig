// SPDX-License-Identifier: GPL-2.0-or-later
//! What the commands that write files from other files share: the
//! result is written under a temporary name beside its target and renamed
//! when complete, nothing is replaced without --force and never the input,
//! and an interrupt removes the unfinished file.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../safe_text.zig");
const progress_line = @import("../media/video/convert.zig").readLine;

var interrupted: std.atomic.Value(bool) = .init(false);

/// The ffmpeg being waited for (0 when none): a signal sent to this program
/// alone (kill, a closed terminal) is passed on to it.
var running_child: std.atomic.Value(std.posix.pid_t) = .init(0);

fn onInterrupt(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
    const pid = running_child.load(.monotonic);
    if (pid > 0) std.posix.kill(pid, .TERM) catch {};
}

/// Note an interrupt instead of dying of it, so the temporary file can be
/// removed. ffmpeg gets the signal too, and stops.
pub fn catchInterrupt() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onInterrupt },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
    std.posix.sigaction(.HUP, &action, null);
}

pub fn wasInterrupted() bool {
    return interrupted.load(.monotonic);
}

/// NAME.EXT beside the input, or in `directory`.
pub fn outputName(arena: Allocator, input: []const u8, directory: ?[]const u8, extension: []const u8) ![]const u8 {
    const name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ std.fs.path.stem(input), extension });
    const dir = directory orelse std.fs.path.dirname(input) orelse return name;
    return std.fs.path.join(arena, &.{ dir, name });
}

/// Whether `target` is named as some other kind of picture than the PNG that
/// would be written into it.
pub fn namedNotPng(target: []const u8) bool {
    const ext = std.fs.path.extension(target);
    for ([_][]const u8{ ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tif", ".tiff" }) |other| {
        if (std.ascii.eqlIgnoreCase(ext, other)) return true;
    }
    return false;
}

/// What a file is, as far as this run can tell: the identity of one that is
/// read or was written. The inode alone can repeat on another device, which
/// the standard library's `Stat` does not name, so size and time join it.
pub const FileId = struct {
    inode: Io.File.INode,
    size: u64,
    mtime_ns: i96,

    fn of(stat: Io.File.Stat) FileId {
        return .{ .inode = stat.inode, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
    }
};

/// The files one run reads and the files it has written. A result may be
/// none of them: a result that replaced an input before it was read, or
/// another result of the same run, loses data that --force never meant to
/// cover (it is for files that were there before the run).
pub const Claims = struct {
    ids: std.ArrayList(FileId) = .empty,

    /// Remember every input; "-" and names that cannot be read are skipped
    /// (they are reported when they are used).
    pub fn init(ctx: cli.Context, inputs: []const []const u8) Claims {
        var c: Claims = .{};
        for (inputs) |in| {
            if (std.mem.eql(u8, in, "-")) continue;
            const stat = Io.Dir.cwd().statFile(ctx.io, in, .{}) catch continue;
            c.ids.append(ctx.gpa, .of(stat)) catch {};
        }
        return c;
    }

    pub fn deinit(c: *Claims, ctx: cli.Context) void {
        c.ids.deinit(ctx.gpa);
    }

    /// Whether `target` is, or is a hard link of, a file in the set. A symbolic
    /// link is looked at itself: it is replaced, not followed.
    pub fn has(c: Claims, io: Io, target: []const u8) bool {
        const stat = Io.Dir.cwd().statFile(io, target, .{ .follow_symlinks = false }) catch return false;
        const id = FileId.of(stat);
        for (c.ids.items) |known| if (std.meta.eql(known, id)) return true;
        return false;
    }

    /// Note that `target` has just been written.
    pub fn wrote(c: *Claims, ctx: cli.Context, target: []const u8) void {
        const stat = Io.Dir.cwd().statFile(ctx.io, target, .{ .follow_symlinks = false }) catch return;
        c.ids.append(ctx.gpa, .of(stat)) catch {};
    }

    /// Whether `target` may be written: not an input, not a result already
    /// written by this run. Says why not.
    pub fn mayWrite(c: Claims, ctx: cli.Context, target: []const u8) bool {
        if (!c.has(ctx.io, target)) return true;
        safe_text.warn(ctx, "{s}: is an input or was written earlier in this run; name another with --output or --output-dir", .{target});
        return false;
    }
};

/// Whether `input` may be converted into `target`; says why not. `claims` are
/// the other inputs and the results so far.
pub fn mayWrite(ctx: cli.Context, claims: Claims, input: []const u8, target: []const u8, force: bool) bool {
    const cwd = Io.Dir.cwd();
    const in_stat = cwd.statFile(ctx.io, input, .{}) catch {
        safe_text.warn(ctx, "{s}: no such file", .{input});
        return false;
    };
    if (in_stat.kind != .file) {
        safe_text.warn(ctx, "{s}: not a regular file", .{input});
        return false;
    }
    // The folder the result goes into must be there: otherwise the program that
    // writes it complains about a temporary name the user never saw.
    if (std.fs.path.dirname(target)) |dir| if (dir.len > 0) {
        const d = cwd.statFile(ctx.io, dir, .{}) catch {
            safe_text.warn(ctx, "{s}: no such directory", .{dir});
            return false;
        };
        if (d.kind != .directory) {
            safe_text.warn(ctx, "{s}: not a directory", .{dir});
            return false;
        }
    };
    // The target itself: a link, even a dangling one, is something that exists.
    const out_stat = cwd.statFile(ctx.io, target, .{ .follow_symlinks = false }) catch return true;
    if (std.meta.eql(FileId.of(out_stat), FileId.of(in_stat))) {
        safe_text.warn(ctx, "{s}: the result would replace the input; name another with --output", .{target});
        return false;
    }
    if (!claims.mayWrite(ctx, target)) return false;
    if (!force) {
        safe_text.warn(ctx, "{s}: exists (use --force to replace it)", .{target});
        return false;
    }
    return true;
}

var partial_counter: std.atomic.Value(u32) = .init(0);

/// A name for the unfinished file, beside the target so that the rename cannot
/// cross file systems, with the extension at the end, by which ffmpeg may
/// choose the container. It is short and does not use the target's own name,
/// so a target of any legal length can be written; the process number and a
/// counter make it unique, and the callers create it exclusively.
pub fn partialName(arena: Allocator, target: []const u8, extension: []const u8) ![]const u8 {
    const dir = std.fs.path.dirname(target);
    return std.fmt.allocPrint(arena, "{s}{s}ut-{d}-{d}.part.{s}", .{
        dir orelse "",         if (dir != null) "/" else "",
        std.os.linux.getpid(), partial_counter.fetchAdd(1, .monotonic),
        extension,
    });
}

/// Write `data` to `target` by way of a new file beside it, with the
/// permissions `permissions` (what the umask leaves of 0666 for
/// `.default_file`). Nothing already there is written through: the temporary
/// is created exclusively, and a link at `target` is replaced itself (with
/// `force`) rather than followed.
pub fn writeBeside(io: Io, arena: Allocator, target: []const u8, data: []const u8, force: bool, permissions: Io.File.Permissions) !void {
    const partial = try partialName(arena, target, "tmp");
    const cwd = Io.Dir.cwd();
    // A leftover or a trap: remove the name, never what it points to.
    cwd.deleteFile(io, partial) catch {};
    try cwd.writeFile(io, .{ .sub_path = partial, .data = data, .flags = .{ .exclusive = true, .permissions = permissions } });
    errdefer discard(io, partial);
    try rename(io, partial, target, force);
}

/// Give the finished file its name, replacing another only with `force`. On
/// failure the partial file is removed and the reason said.
pub fn publish(ctx: cli.Context, from: []const u8, to: []const u8, force: bool) bool {
    rename(ctx.io, from, to, force) catch |e| {
        discard(ctx.io, from);
        if (e == error.PathAlreadyExists)
            safe_text.warn(ctx, "{s}: exists (use --force to replace it)", .{to})
        else
            safe_text.warn(ctx, "{s}: cannot be written", .{to});
        return false;
    };
    return true;
}

fn rename(io: Io, from: []const u8, to: []const u8, force: bool) !void {
    const cwd = Io.Dir.cwd();
    if (!force) {
        if (Io.Dir.renamePreserve(cwd, from, cwd, to, io)) return else |e| {
            // Some file systems cannot promise not to replace; look first.
            if (e != error.OperationUnsupported) return e;
            if (cwd.statFile(io, to, .{})) |_| return error.PathAlreadyExists else |_| {}
        }
    }
    try Io.Dir.rename(cwd, from, cwd, to, io);
}

pub fn discard(io: Io, partial: []const u8) void {
    Io.Dir.cwd().deleteFile(io, partial) catch {};
}

pub const Outcome = enum { done, failed, no_ffmpeg, interrupted };

pub const Run = struct {
    argv: []const []const u8,
    /// Named in the progress line.
    input: []const u8,
    /// Seconds the result will last; with `progress` gives a percentage.
    total: ?f64 = null,
    progress: bool = false,
    /// Bytes for ffmpeg's standard input.
    feed: ?[]const u8 = null,
};

/// Run ffmpeg to the end, passing on what it says.
pub fn ffmpeg(ctx: cli.Context, r: Run) Outcome {
    var child = std.process.spawn(ctx.io, .{
        .argv = r.argv,
        .stdin = if (r.feed != null) .pipe else .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch |e| {
        if (e == error.FileNotFound) {
            safe_text.warn(ctx, "ffmpeg not found: install FFmpeg to convert", .{});
            return .no_ffmpeg;
        }
        safe_text.warn(ctx, "cannot start ffmpeg", .{});
        return .failed;
    };
    if (r.feed) |bytes| {
        // A failed write means ffmpeg gave up; its status and words say why.
        // It is silent while reading unless something is wrong, so its error
        // pipe cannot fill up in the meantime.
        child.stdin.?.writeStreamingAll(ctx.io, bytes) catch {};
        child.stdin.?.close(ctx.io);
        child.stdin = null;
    }
    running_child.store(child.id orelse 0, .monotonic);
    follow(ctx, child.stderr.?, r.input, r.total, r.progress);
    const term = child.wait(ctx.io) catch null;
    running_child.store(0, .monotonic);
    if (wasInterrupted()) return .interrupted;
    return if (term != null and term.? == .exited and term.?.exited == 0) .done else .failed;
}

/// Read ffmpeg's reports to the end, showing progress and passing on what it
/// says with control characters removed.
fn follow(ctx: cli.Context, pipe: Io.File, input: []const u8, total: ?f64, progress: bool) void {
    var buf: [4096]u8 = undefined;
    var reader = pipe.readerStreaming(ctx.io, &buf);
    var shown: u32 = 101;
    var err_buf: [1024]u8 = undefined;
    var err = Io.File.stderr().writerStreaming(ctx.io, &err_buf);
    const w = &err.interface;
    var name_buf: [200]u8 = undefined;
    const name = clean(&name_buf, std.fs.path.basename(input));
    while (true) {
        const line = (reader.interface.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => {
                reader.interface.tossBuffered();
                continue;
            },
            error.ReadFailed => break,
        }) orelse break;
        switch (progress_line(line)) {
            .position => |at| {
                const t = total orelse continue;
                if (!progress or t <= 0) continue;
                const percent: u32 = @intFromFloat(std.math.clamp(at / t * 100, 0, 100));
                if (percent == shown) continue;
                shown = percent;
                w.print("\r{s}: {d}%", .{ name, percent }) catch {};
                w.flush() catch {};
            },
            .report => {},
            .message => {
                if (shown <= 100) w.writeByte('\n') catch {};
                shown = 101;
                var message_buf: [500]u8 = undefined;
                w.print("ffmpeg: {s}\n", .{clean(&message_buf, line)}) catch {};
                w.flush() catch {};
            },
        }
    }
    if (shown <= 100) w.writeByte('\n') catch {};
    w.flush() catch {};
}

/// `text` as it may be written to a terminal, cut to the buffer.
fn clean(out: []u8, text: []const u8) []const u8 {
    return safe_text.copy(out, text, .mark);
}

/// The command as it could be typed, without the progress options.
pub fn writeCommand(w: *Io.Writer, args: []const []const u8) Io.Writer.Error!void {
    var first = true;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-progress") or std.mem.eql(u8, a, "pipe:2") or std.mem.eql(u8, a, "-nostats")) continue;
        if (!first) try w.writeByte(' ');
        first = false;
        try writeShell(w, a);
    }
    try w.writeByte('\n');
}

/// One argument, quoted for a POSIX shell if it needs it.
fn writeShell(w: *Io.Writer, arg: []const u8) Io.Writer.Error!void {
    var plain = arg.len > 0;
    for (arg) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_./:=+,", c) == null) plain = false;
    }
    if (plain) return w.writeAll(arg);
    try w.writeByte('\'');
    for (arg) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    try w.writeByte('\'');
}

test "names of results" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a/b.webm", try outputName(arena.allocator(), "a/b.mp4", null, "webm"));
    try std.testing.expectEqualStrings("out/b.gif", try outputName(arena.allocator(), "a/b.mp4", "out", "gif"));
    try std.testing.expectEqualStrings("b.mp4", try outputName(arena.allocator(), "b.mov", null, "mp4"));
}

test "quoting for the shell" {
    var buf: [100]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeCommand(&w, &.{ "ffmpeg", "-nostats", "file:it's here.mp4" });
    try std.testing.expectEqualStrings("ffmpeg 'file:it'\\''s here.mp4'\n", w.buffered());
}

test "pictures named as something else" {
    try std.testing.expect(namedNotPng("a/b.JPG"));
    try std.testing.expect(!namedNotPng("b.png"));
    try std.testing.expect(!namedNotPng("thumbnail"));
}

test "writing beside a target never goes through a link" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "victim", .data = "keep" });
    try tmp.dir.symLink(io, "victim", "out.png", .{});
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root_dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const out = try std.fmt.allocPrint(a, "{s}/out.png", .{root_dir});

    try t.expectError(error.PathAlreadyExists, writeBeside(io, a, out, "new", false, .default_file));
    try writeBeside(io, a, out, "new", true, .fromMode(0o600));
    var got: [16]u8 = undefined;
    try t.expectEqualStrings("keep", try tmp.dir.readFile(io, "victim", &got));
    try t.expectEqualStrings("new", try tmp.dir.readFile(io, "out.png", &got));
    const made = try tmp.dir.statFile(io, "out.png", .{ .follow_symlinks = false });
    try t.expectEqual(.file, made.kind);
    // Exactly the mode asked for: 0600 is not what a umask leaves of 0666.
    try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(made.permissions.toMode() & 0o7777)));
    // The temporary's own name already taken by a link: it is not followed.
    const before = partial_counter.load(.monotonic);
    const taken = try partialName(a, out, "tmp");
    partial_counter.store(before, .monotonic);
    try Io.Dir.cwd().symLink(io, "victim", taken, .{});
    try writeBeside(io, a, out, "newer", true, .default_file);
    try t.expectEqualStrings("keep", try tmp.dir.readFile(io, "victim", &got));
    try t.expectEqualStrings("newer", try tmp.dir.readFile(io, "out.png", &got));
}

test "a result name as long as the file system allows can be written" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var name: [255]u8 = undefined;
    @memset(&name, 'n');
    @memcpy(name[251..], ".png");
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root_dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const out = try std.fmt.allocPrint(a, "{s}/{s}", .{ root_dir, name });
    try writeBeside(io, a, out, "x", false, .default_file);
    _ = try tmp.dir.statFile(io, &name, .{});
    // The unfinished name of a long target is short, and keeps the extension.
    const partial = try partialName(a, out, "qoi");
    try t.expect(std.fs.path.basename(partial).len < 40);
    try t.expect(std.mem.endsWith(u8, partial, ".part.qoi"));
}

test "a result may not be an input or an earlier result of the run" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "photo.png", .data = "original" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root_dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const input = try std.fmt.allocPrint(a, "{s}/photo.png", .{root_dir});
    const other = try std.fmt.allocPrint(a, "{s}/other.png", .{root_dir});
    const alias = try std.fmt.allocPrint(a, "{s}/./photo.png", .{root_dir});

    var claims: Claims = .{};
    defer claims.ids.deinit(t.allocator);
    // Written as an input of the run.
    try claims.ids.append(t.allocator, FileId.of(try Io.Dir.cwd().statFile(io, input, .{})));
    try t.expect(claims.has(io, input));
    try t.expect(claims.has(io, alias));
    try t.expect(!claims.has(io, other));
    // A link to the input is a name of its own: it is replaced, not followed.
    try tmp.dir.symLink(io, "photo.png", "link.png", .{});
    try t.expect(!claims.has(io, try std.fmt.allocPrint(a, "{s}/link.png", .{root_dir})));
    // A result written by the run is claimed too.
    try writeBeside(io, a, other, "result", false, .default_file);
    try t.expect(!claims.has(io, other));
    try claims.ids.append(t.allocator, FileId.of(try Io.Dir.cwd().statFile(io, other, .{ .follow_symlinks = false })));
    try t.expect(claims.has(io, other));
}

test "ffmpeg's words are cleaned like names, and a cut never splits a character" {
    try safe_text.expectHostileCleaned(struct {
        fn f(in: []const u8, out: []u8) []const u8 {
            return clean(out, in);
        }
    }.f);
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("a\u{e9}", clean(&small, "a\u{e9}\u{e9}"));
}
