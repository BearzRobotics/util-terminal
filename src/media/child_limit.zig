// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The memory limit of a forked child. RLIMIT_AS counts the whole address
//! space, including what the child inherits, so a fixed figure would fail in
//! a program that already has much mapped. Linux only.

const std = @import("std");
const linux = std.os.linux;

/// Let this process map `more` bytes beyond what it has now. For a child to
/// call on itself; allocates nothing.
pub fn allow(more: u64) void {
    const limit = (mapped() orelse return) +| more;
    _ = linux.setrlimit(.AS, &.{ .cur = limit, .max = limit });
}

/// Bytes of address space in use; null if the system does not say.
fn mapped() ?u64 {
    const fd = linux.open("/proc/self/statm", .{}, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    var buf: [128]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    const end = std.mem.indexOfScalar(u8, buf[0..n], ' ') orelse return null;
    const pages = std.fmt.parseInt(u64, buf[0..end], 10) catch return null;
    return pages *| std.heap.pageSize();
}

test "the size of the address space is read" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const before = mapped().?;
    try std.testing.expect(before > 0);
    // A mapping of 64 MiB shows in the size (and goes again when freed).
    const big = try std.heap.page_allocator.alloc(u8, 64 << 20);
    const during = mapped().?;
    std.heap.page_allocator.free(big);
    try std.testing.expect(during >= before + (64 << 20));
    try std.testing.expect(mapped().? < during);
}
