// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Run work on an untrusted document in a forked child (decision 0009), so
//! that a panic, a stack overflow or a runaway loop in the parser loses that
//! one file and not the program. The child computes from memory it shares
//! (copy on write) with the parent and sends its output back through a pipe.
//!
//! This contains crashes and bounds CPU time and memory. It is not a sandbox:
//! the child has the same rights as the parent. Linux only; elsewhere, or if
//! no child can be made, the work runs in this process.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const child_limit = @import("../child_limit.zig");

/// Longest a child may use the CPU (the kernel then kills it).
const cpu_seconds = 60;
/// Most a child may map beyond what it starts with.
const address_space: u64 = 4 << 30;
/// Most output taken from one child.
pub const max_output: usize = 64 << 20;

pub const Status = union(enum) {
    /// What the work returned.
    exited: u8,
    /// The child panicked, was killed or ran out of its limits.
    crashed,
    /// It produced more than `max_output`.
    too_much_output,
};

pub const Result = struct {
    /// What the work wrote; from `gpa`. Empty unless `status` is `exited`.
    output: []u8,
    status: Status,
};

/// Call `work(arg, arena, writer)`. The arena and writer live in the child.
pub fn run(gpa: Allocator, arg: anytype, comptime work: fn (@TypeOf(arg), Allocator, *Io.Writer) u8) Allocator.Error!Result {
    if (builtin.os.tag != .linux) return inProcess(gpa, arg, work);
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return inProcess(gpa, arg, work);
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return inProcess(gpa, arg, work);
    }
    if (forked == 0) {
        _ = linux.close(fds[0]);
        _ = linux.setrlimit(.CPU, &.{ .cur = cpu_seconds, .max = cpu_seconds });
        child_limit.allow(address_space);
        // A panic's trace is not shown; the parent reports what happened.
        _ = linux.close(2);
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        var out: Io.Writer.Allocating = .init(arena.allocator());
        const code = work(arg, arena.allocator(), &out.writer);
        var rest = out.written();
        while (rest.len > 0) {
            const n = linux.write(fds[1], rest.ptr, rest.len);
            switch (linux.errno(n)) {
                .SUCCESS => rest = rest[n..],
                .INTR => {},
                else => linux.exit_group(255),
            }
        }
        linux.exit_group(code);
    }
    _ = linux.close(fds[1]);

    var collected: std.ArrayList(u8) = .empty;
    errdefer collected.deinit(gpa);
    var overflow = false;
    var failed: ?Allocator.Error = null;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = linux.read(fds[0], &buf, buf.len);
        const err = linux.errno(n);
        if (err == .INTR) continue;
        if (err != .SUCCESS or n == 0) break;
        if (collected.items.len + n > max_output) {
            overflow = true;
            break;
        }
        collected.appendSlice(gpa, buf[0..n]) catch |e| {
            failed = e;
            break;
        };
    }
    _ = linux.close(fds[0]);
    // A child still writing gets SIGPIPE; kill it in case it is not writing.
    if (overflow or failed != null) _ = linux.kill(@intCast(forked), .KILL);
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(@intCast(forked), &status, 0)) == .INTR) {}
    if (failed) |e| return e;
    const raw: u32 = @bitCast(status);
    const outcome: Status = if (overflow)
        .too_much_output
    else if (linux.W.IFEXITED(raw) and linux.W.EXITSTATUS(raw) != 255)
        .{ .exited = linux.W.EXITSTATUS(raw) }
    else
        .crashed;
    if (outcome != .exited) collected.clearRetainingCapacity();
    return .{ .output = try collected.toOwnedSlice(gpa), .status = outcome };
}

fn inProcess(gpa: Allocator, arg: anytype, comptime work: fn (@TypeOf(arg), Allocator, *Io.Writer) u8) Allocator.Error!Result {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: Io.Writer.Allocating = .init(arena.allocator());
    const code = work(arg, arena.allocator(), &out.writer);
    return .{ .output = try gpa.dupe(u8, out.written()), .status = .{ .exited = code } };
}

fn echo(text: []const u8, _: Allocator, w: *Io.Writer) u8 {
    w.writeAll(text) catch return 9;
    return 3;
}

fn boom(_: void, _: Allocator, w: *Io.Writer) u8 {
    w.writeAll("half") catch {};
    @panic("boom");
}

test "output and status come back from the child" {
    const t = std.testing;
    const r = try run(t.allocator, @as([]const u8, "hello"), echo);
    defer t.allocator.free(r.output);
    try t.expectEqualStrings("hello", r.output);
    try t.expectEqual(Status{ .exited = 3 }, r.status);
}

test "more output than a pipe holds" {
    const t = std.testing;
    const big = try t.allocator.alloc(u8, 1 << 20);
    defer t.allocator.free(big);
    @memset(big, 'x');
    const r = try run(t.allocator, @as([]const u8, big), echo);
    defer t.allocator.free(r.output);
    try t.expectEqual(big.len, r.output.len);
}

fn allocate(_: void, arena: Allocator, w: *Io.Writer) u8 {
    const some = arena.alloc(u8, 1 << 20) catch return 1;
    w.writeByte(@intCast(some.len >> 20)) catch return 2;
    return 0;
}

test "what the parent has mapped does not count against a child" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    // Address space only, more than a child is allowed to add.
    const len: usize = std.math.cast(usize, address_space + (1 << 30)) orelse return error.SkipZigTest;
    const m = linux.mmap(null, len, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    if (linux.errno(m) != .SUCCESS) return error.SkipZigTest;
    defer _ = linux.munmap(@ptrFromInt(m), len);
    const r = try run(t.allocator, {}, allocate);
    defer t.allocator.free(r.output);
    try t.expectEqual(Status{ .exited = 0 }, r.status);
}

test "a child that panics is reported and its output dropped" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    const r = try run(t.allocator, {}, boom);
    defer t.allocator.free(r.output);
    try t.expectEqual(Status.crashed, r.status);
    try t.expectEqual(@as(usize, 0), r.output.len);
}
