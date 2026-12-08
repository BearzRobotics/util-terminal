// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Picture ids for the Kitty graphics protocol that differ from run to run.
//!
//! A terminal replaces the picture that has the same id as a new one, and
//! removes its placements. A program that always used the same id would make
//! its second run wipe what the first left on the screen (and, at the same
//! moment, two programs could read each other's replies). So every run takes
//! its own id, from its process id and the clock.

const std = @import("std");
const Io = std.Io;

/// Ids a run may use: this many from its base.
pub const span_per_run: u32 = 1 << 20;
/// Ids below this are left to fixed uses (the detection query, tests).
pub const floor: u32 = 100_000;

/// The first picture id of a run, from its process id and the time, in
/// `[floor, 2^31 - span_per_run)`. Two runs get different ids unless their
/// pid and nanosecond clock both agree.
pub fn runIdBase(pid: u32, nanos: i96) u32 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&pid));
    h.update(std.mem.asBytes(&nanos));
    const room: u64 = (1 << 31) - span_per_run - floor;
    return floor + @as(u32, @intCast(h.final() % room));
}

/// An id base for this run, now.
pub fn forThisRun(io: Io) u32 {
    return runIdBase(@intCast(std.os.linux.getpid()), Io.Timestamp.now(io, .real).toNanoseconds());
}

test "runIdBase: stays in range and differs between runs" {
    const t = std.testing;
    const a = runIdBase(1234, 1_700_000_000_000_000_000);
    const b = runIdBase(1235, 1_700_000_000_000_000_000);
    const c = runIdBase(1234, 1_700_000_000_000_000_001);
    try t.expect(a != b and a != c and b != c);
    for ([_]u32{ 0, 1, 4_000_000, std.math.maxInt(u32) }) |pid| {
        const id = runIdBase(pid, 123456789);
        try t.expect(id >= floor and id + span_per_run < (1 << 31));
    }
}
