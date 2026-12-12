// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! How fast a terminal takes picture frames, the way a video player would
//! send them: one image id replaced each frame, each frame followed by a query
//! the terminal answers in order (so its reply says the frame has been
//! processed). Not meaningful through a multiplexer, where replies are not in
//! order.
//!
//! Four measurements: the round trip of the query alone (the floor for any
//! frame), raw RGBA frames at several sizes, PNG frames at one size (what a
//! terminal that decodes PNG must do), and a paced run at a fixed frame rate
//! that counts the frames that could not be shown in time.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const kitty = @import("kitty").graphics;
const kg = @import("kitty_graphics.zig");
const transfer = @import("../transfer.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;

pub const Result = kg.Result;
pub const Error = SessionError || error{OutOfMemory};

/// Image id of the benchmark picture.
/// The picture id of this run; see `useRunId`.
pub var bench_id: u32 = 7100;

/// Take an id that differs from run to run, so a second bench (or any other
/// program) never replaces this one's picture. Call once before the first frame.
pub fn useRunId(io: Io) void {
    bench_id = @import("../picture_id.zig").forThisRun(io);
}

pub const Case = struct { width: u32, height: u32 };

pub const cases = [_]Case{
    .{ .width = 320, .height = 180 },
    .{ .width = 640, .height = 360 },
    .{ .width = 960, .height = 540 },
    .{ .width = 1360, .height = 768 },
};

/// The size used for the PNG and paced measurements.
pub const mid_case: Case = .{ .width = 640, .height = 360 };

/// Most frames and longest time spent on one size.
pub const max_frames: u32 = 90;
pub const max_seconds: f64 = 2.0;

/// Whether this build's own encoding time is inflated by missing optimisation.
pub const slow_build = builtin.mode == .debug;

pub const Format = enum {
    raw,
    png,
    rgb,
    shm,

    pub fn label(f: Format) []const u8 {
        return switch (f) {
            .raw => "raw RGBA",
            .png => "PNG (stored)",
            .rgb => "raw RGB",
            .shm => "RGB in shared memory",
        };
    }
};

pub const Stats = struct {
    frames: u32 = 0,
    /// Frames skipped because the player was already late (paced runs).
    dropped: u32 = 0,
    wall_seconds: f64 = 0,
    /// Mean milliseconds to encode a frame (this program's work).
    encode_ms: f64 = 0,
    /// Mean milliseconds from sending a frame to the terminal's answer.
    ack_ms: f64 = 0,
    worst_ack_ms: f64 = 0,
    /// Bytes of picture data per frame (raw pixels, or the PNG file).
    frame_bytes: u64 = 0,

    pub fn fps(s: Stats) f64 {
        return if (s.wall_seconds > 0) @as(f64, @floatFromInt(s.frames)) / s.wall_seconds else 0;
    }

    /// Picture data the terminal took per second, in MiB.
    pub fn mibPerSecond(s: Stats) f64 {
        if (s.ack_ms <= 0) return 0;
        return (@as(f64, @floatFromInt(s.frame_bytes)) / (1024 * 1024)) / (s.ack_ms / 1000);
    }
};

fn ms(from: Io.Timestamp, to: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(from.durationTo(to).toNanoseconds())) / 1e6;
}

/// Time of the question alone, with nothing sent before it: no frame can
/// cost less than this.
pub fn roundTrip(session: *Session, o: kg.Options, buf: []u8, mean_ms: *f64, worst_ms: *f64) SessionError!void {
    const samples = 20;
    var total: f64 = 0;
    worst_ms.* = 0;
    for (0..samples) |_| {
        const t0 = Io.Timestamp.now(session.io, .awake);
        _ = try kg.exchange(session, "", o, bench_id, null, buf);
        const d = ms(t0, Io.Timestamp.now(session.io, .awake));
        total += d;
        worst_ms.* = @max(worst_ms.*, d);
    }
    mean_ms.* = total / samples;
}

/// A picture with something in every pixel, so nothing compresses away.
fn fillPixels(px: []u8, case: Case) void {
    for (0..case.height) |y| {
        for (0..case.width) |x| {
            const i = (y * case.width + x) * 4;
            px[i] = @truncate(x);
            px[i + 1] = @truncate(y);
            px[i + 2] = @truncate(x ^ y);
            px[i + 3] = 255;
        }
    }
}

const Sender = struct {
    gpa: Allocator,
    case: Case,
    format: Format,
    px: []u8,
    req: Io.Writer.Allocating,
    png: std.ArrayList(u8) = .empty,
    io: Io = undefined,
    /// The frame waiting to be read from shared memory.
    ready: ?transfer.Prepared = null,

    fn init(gpa: Allocator, case: Case, format: Format) Error!Sender {
        const px = try gpa.alloc(u8, @as(usize, case.width) * case.height * 4);
        fillPixels(px, case);
        return .{ .gpa = gpa, .case = case, .format = format, .px = px, .req = .init(gpa) };
    }

    fn deinit(s: *Sender) void {
        s.gpa.free(s.px);
        s.req.deinit();
        s.png.deinit(s.gpa);
        s.release();
    }

    fn release(s: *Sender) void {
        if (s.ready) |*r| r.deinit(s.io, s.gpa);
        s.ready = null;
    }

    /// Encode frame number `n` into `req`; returns the picture bytes.
    fn encode(s: *Sender, n: u32, o: kg.Options) Error!u64 {
        s.px[0] = @truncate(n);
        s.req.clearRetainingCapacity();
        var data: []const u8 = s.px;
        if (s.format == .png) {
            s.png.clearRetainingCapacity();
            try pngStored(s.gpa, &s.png, s.px, s.case.width, s.case.height);
            data = s.png.items;
        }
        s.release();
        var sent: u64 = data.len;
        if (s.format == .shm) {
            s.ready = transfer.Prepared.init(s.io, s.gpa, .shared_memory, s.case.width, s.case.height, s.px);
            if (s.ready.?.method != .shared_memory) return error.OutOfMemory;
            data = s.ready.?.object.?.name();
        }
        if (s.format == .rgb or s.format == .shm) sent = s.px.len / 4 * 3;
        kitty.writeImage(&s.req.writer, data, .{
            .format = switch (s.format) {
                .png => .png,
                .raw => .rgba,
                .rgb, .shm => .rgb,
            },
            .drop_alpha = s.format == .rgb,
            .medium = if (s.format == .shm) .shared_memory else .direct,
            .width = s.case.width,
            .height = s.case.height,
            .columns = 40,
            .rows = 12,
            .id = bench_id,
            .keep_cursor = true,
            .quiet = false,
            .report_errors = true,
            .passthrough = o.mode,
        }) catch return error.OutOfMemory;
        return sent;
    }
};

/// Send as many frames as fit the budget, one after the other, each waiting
/// for the terminal's answer.
pub fn run(session: *Session, gpa: Allocator, o: kg.Options, case: Case, format: Format, buf: []u8, stats: *Stats) Error!Result {
    var s = try Sender.init(gpa, case, format);
    s.io = session.io;
    defer s.deinit();
    stats.* = .{};
    const io = session.io;
    const start = Io.Timestamp.now(io, .awake);
    var enc_total: f64 = 0;
    var ack_total: f64 = 0;
    var n: u32 = 0;
    while (n < max_frames) : (n += 1) {
        const t0 = Io.Timestamp.now(io, .awake);
        stats.frame_bytes = try s.encode(n, o);
        const t1 = Io.Timestamp.now(io, .awake);
        const reply = try kg.exchange(session, s.req.written(), o, bench_id, null, buf);
        const t2 = Io.Timestamp.now(io, .awake);
        if (reply) |r| if (!r.ok) return .{ .outcome = .fail, .message = r.message };
        enc_total += ms(t0, t1);
        const ack = ms(t1, t2);
        ack_total += ack;
        stats.worst_ack_ms = @max(stats.worst_ack_ms, ack);
        stats.frames = n + 1;
        if (ms(start, t2) / 1000 >= max_seconds) break;
    }
    stats.wall_seconds = ms(start, Io.Timestamp.now(io, .awake)) / 1000;
    const count: f64 = @floatFromInt(@max(stats.frames, 1));
    stats.encode_ms = enc_total / count;
    stats.ack_ms = ack_total / count;
    return .{ .outcome = .pass };
}

/// Play at `rate` frames a second for `seconds`: each frame is due at a fixed
/// time; one that is a whole frame late is dropped, as a player would.
pub fn paced(session: *Session, gpa: Allocator, o: kg.Options, case: Case, rate: u32, seconds: u32, buf: []u8, stats: *Stats) Error!Result {
    var s = try Sender.init(gpa, case, .raw);
    defer s.deinit();
    stats.* = .{};
    const io = session.io;
    const interval_ms: f64 = 1000.0 / @as(f64, @floatFromInt(rate));
    const total_frames: u32 = rate * seconds;
    const start = Io.Timestamp.now(io, .awake);
    var enc_total: f64 = 0;
    var ack_total: f64 = 0;
    var n: u32 = 0;
    while (n < total_frames) {
        const due = @as(f64, @floatFromInt(n)) * interval_ms;
        const now = ms(start, Io.Timestamp.now(io, .awake));
        if (now < due) {
            io.sleep(Io.Duration.fromNanoseconds(@intFromFloat((due - now) * 1e6)), .awake) catch {};
        } else {
            const behind: u32 = @intFromFloat((now - due) / interval_ms);
            if (behind >= 1) {
                stats.dropped += behind;
                n += behind;
                continue;
            }
        }
        const t0 = Io.Timestamp.now(io, .awake);
        stats.frame_bytes = try s.encode(n, o);
        const t1 = Io.Timestamp.now(io, .awake);
        const reply = try kg.exchange(session, s.req.written(), o, bench_id, null, buf);
        const t2 = Io.Timestamp.now(io, .awake);
        if (reply) |r| if (!r.ok) return .{ .outcome = .fail, .message = r.message };
        enc_total += ms(t0, t1);
        const ack = ms(t1, t2);
        ack_total += ack;
        stats.worst_ack_ms = @max(stats.worst_ack_ms, ack);
        stats.frames += 1;
        n += 1;
    }
    stats.wall_seconds = ms(start, Io.Timestamp.now(io, .awake)) / 1000;
    const count: f64 = @floatFromInt(@max(stats.frames, 1));
    stats.encode_ms = enc_total / count;
    stats.ack_ms = ack_total / count;
    return .{ .outcome = .pass };
}

/// Remove the benchmark picture.
pub fn cleanup(session: *Session, o: kg.Options) SessionError!void {
    var b: [128]u8 = undefined;
    var w = Io.Writer.fixed(&b);
    kitty.writeDeleteImage(&w, bench_id, true, o.mode) catch unreachable;
    try session.write(w.buffered());
}

// ---------------------------------------------------------------- PNG

/// A PNG of RGBA pixels with the pixel data stored, not compressed: the
/// terminal still has to parse and unfilter it, but compression is not what
/// is being measured.
fn pngStored(gpa: Allocator, out: *std.ArrayList(u8), rgba: []const u8, width: u32, height: u32) Allocator.Error!void {
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(gpa, out, "IHDR", &ihdr);

    // Raw scanlines, each with filter byte 0.
    const stride = @as(usize, width) * 4;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    try raw.ensureTotalCapacity(gpa, (stride + 1) * height);
    for (0..height) |y| {
        raw.appendAssumeCapacity(0);
        raw.appendSliceAssumeCapacity(rgba[y * stride ..][0..stride]);
    }
    // zlib stream of stored blocks.
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var rest: []const u8 = raw.items;
    while (true) {
        const n = @min(rest.len, 65535);
        const last: u8 = if (n == rest.len) 1 else 0;
        try z.append(gpa, last);
        var len: [4]u8 = undefined;
        std.mem.writeInt(u16, len[0..2], @intCast(n), .little);
        std.mem.writeInt(u16, len[2..4], @intCast(~@as(u16, @intCast(n))), .little);
        try z.appendSlice(gpa, &len);
        try z.appendSlice(gpa, rest[0..n]);
        rest = rest[n..];
        if (last == 1) break;
    }
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(raw.items), .big);
    try z.appendSlice(gpa, &adler);
    try chunk(gpa, out, "IDAT", z.items);
    try chunk(gpa, out, "IEND", "");
}

fn chunk(gpa: Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) Allocator.Error!void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(gpa, &c);
}

test "stats: frames per second and throughput" {
    const s: Stats = .{ .frames = 30, .wall_seconds = 1.5, .ack_ms = 100, .frame_bytes = 1024 * 1024 };
    try std.testing.expectApproxEqAbs(@as(f64, 20), s.fps(), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 10), s.mibPerSecond(), 0.0001);
    try std.testing.expectEqual(@as(f64, 0), (Stats{}).fps());
}

test "the stored PNG is well formed and decodes to the same pixels" {
    const t = std.testing;
    const decode = @import("../../media/image/decode.zig");
    decode.isolate_decoding = false;
    defer decode.isolate_decoding = true;
    // One block; two blocks (80100 raw bytes); exactly one full block, and the
    // block of 65535 bytes plus one more byte.
    for ([_][2]u32{ .{ 70, 40 }, .{ 200, 100 }, .{ 64, 255 }, .{ 64, 256 } }) |size| {
        const px = try t.allocator.alloc(u8, size[0] * size[1] * 4);
        defer t.allocator.free(px);
        fillPixels(px, .{ .width = size[0], .height = size[1] });
        var png: std.ArrayList(u8) = .empty;
        defer png.deinit(t.allocator);
        try pngStored(t.allocator, &png, px, size[0], size[1]);
        const d = try decode.decode(t.allocator, png.items);
        defer d.deinit(t.allocator);
        try t.expectEqual(@as(usize, size[0]), d.width);
        try t.expectEqual(@as(usize, size[1]), d.height);
        try t.expectEqualSlices(u8, px, d.rgba);
    }
}
