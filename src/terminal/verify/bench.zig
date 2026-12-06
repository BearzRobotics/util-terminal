// SPDX-License-Identifier: GPL-2.0-or-later
//! How fast a terminal takes raw pixel frames, the way a video player would
//! send them: one image id, replaced each frame, each frame followed by a
//! query the terminal answers in order (so its reply says the frame has been
//! processed). Not meaningful through a multiplexer, where replies are not in
//! order.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const kitty = @import("../../protocol/graphics/kitty.zig");
const kg = @import("kitty_graphics.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;

pub const Result = kg.Result;

/// Image id of the benchmark picture.
pub const bench_id: u32 = 7100;

pub const Case = struct { width: u32, height: u32 };

pub const cases = [_]Case{
    .{ .width = 320, .height = 180 },
    .{ .width = 640, .height = 360 },
    .{ .width = 960, .height = 540 },
    .{ .width = 1360, .height = 768 },
};

/// Most frames and longest time spent on one size.
pub const max_frames: u32 = 90;
pub const max_seconds: f64 = 2.0;

pub const Stats = struct {
    frames: u32 = 0,
    seconds: f64 = 0,
    mean_ms: f64 = 0,
    worst_ms: f64 = 0,
    frame_bytes: u64 = 0,

    pub fn fps(s: Stats) f64 {
        return if (s.seconds > 0) @as(f64, @floatFromInt(s.frames)) / s.seconds else 0;
    }
};

/// Send frames of `case` for a little while and measure. `Result.outcome` is
/// `pass` when the terminal took them all, `fail` when it refused one.
pub fn run(session: *Session, gpa: Allocator, o: kg.Options, case: Case, buf: []u8, stats: *Stats) (SessionError || error{OutOfMemory})!Result {
    const px = try gpa.alloc(u8, @as(usize, case.width) * case.height * 4);
    defer gpa.free(px);
    // A picture with something in every pixel, so nothing compresses away.
    for (0..case.height) |y| {
        for (0..case.width) |x| {
            const i = (y * case.width + x) * 4;
            px[i] = @truncate(x);
            px[i + 1] = @truncate(y);
            px[i + 2] = @truncate(x ^ y);
            px[i + 3] = 255;
        }
    }
    var req: Io.Writer.Allocating = .init(gpa);
    defer req.deinit();

    stats.* = .{ .frame_bytes = px.len };
    const io = session.io;
    const start = Io.Timestamp.now(io, .awake);
    var total_ns: f64 = 0;
    var frame: u32 = 0;
    while (frame < max_frames) : (frame += 1) {
        const t0 = Io.Timestamp.now(io, .awake);
        // Change the picture a little each frame.
        px[0] = @truncate(frame);
        req.clearRetainingCapacity();
        kitty.writeImage(&req.writer, px, .{
            .format = .rgba,
            .width = case.width,
            .height = case.height,
            .columns = 40,
            .rows = 12,
            .id = bench_id,
            .keep_cursor = true,
            .quiet = false,
            .report_errors = true,
            .passthrough = o.mode,
        }) catch return error.OutOfMemory;
        const reply = try kg.exchange(session, req.written(), o, bench_id, null, buf);
        const t1 = Io.Timestamp.now(io, .awake);
        if (reply) |r| if (!r.ok) return .{ .outcome = .fail, .message = r.message };
        const ns: f64 = @floatFromInt(t0.durationTo(t1).toNanoseconds());
        total_ns += ns;
        stats.worst_ms = @max(stats.worst_ms, ns / 1e6);
        stats.frames = frame + 1;
        const elapsed: f64 = @floatFromInt(start.durationTo(t1).toNanoseconds());
        if (elapsed / 1e9 >= max_seconds) break;
    }
    stats.seconds = total_ns / 1e9;
    stats.mean_ms = if (stats.frames > 0) total_ns / 1e6 / @as(f64, @floatFromInt(stats.frames)) else 0;
    return .{ .outcome = .pass };
}

/// Remove the benchmark picture.
pub fn cleanup(session: *Session, o: kg.Options) SessionError!void {
    var b: [128]u8 = undefined;
    var w = Io.Writer.fixed(&b);
    kitty.writeDeleteImage(&w, bench_id, true, o.mode) catch unreachable;
    try session.write(w.buffered());
}

test "stats: frames per second from the time spent" {
    const s: Stats = .{ .frames = 30, .seconds = 1.5 };
    try std.testing.expectApproxEqAbs(@as(f64, 20), s.fps(), 0.0001);
    try std.testing.expectEqual(@as(f64, 0), (Stats{}).fps());
}
