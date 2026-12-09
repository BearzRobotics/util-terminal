// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Ending a child whose output is no longer wanted.

const std = @import("std");
const Io = std.Io;

/// Kill and reap `child`. Not a polite request first: ffmpeg answers SIGTERM
/// by finishing what it is writing, which never happens once its pipe is no
/// longer read, and the caller would wait for it forever.
pub fn stop(child: *std.process.Child, io: Io) void {
    if (child.id) |id| _ = std.os.linux.kill(id, .KILL);
    child.kill(io);
}

test "a child that will not take no for an answer is still ended" {
    const t = std.testing;
    var child = std.process.spawn(t.io, .{ .argv = &.{ "sh", "-c", "trap '' TERM; exec sleep 600" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return error.SkipZigTest;
    // Time to set the trap.
    try t.io.sleep(Io.Duration.fromMilliseconds(200), .awake);
    stop(&child, t.io);
    try t.expect(child.id == null);
}
