// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! How pixel data reaches the terminal (docs/decisions/0008): inside the
//! escape codes, the same compressed with zlib (`o=z`), or through a POSIX
//! shared memory object that the terminal reads (`t=s`).
//!
//! Neither of the last two is assumed. Each is tried with a query (`a=q`) that
//! makes the terminal load a small picture that way. For shared memory a good
//! answer also shows that the terminal runs on this machine and may read our
//! objects, which no environment variable can show.
//!
//! Shared memory objects are made as files in /dev/shm, which is what
//! `shm_open` does on Linux. The terminal unlinks an object after reading it;
//! we unlink it too, once the terminal has answered, in case it did not.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const kitty = @import("../protocol/graphics/kitty.zig");
const renderer = @import("../protocol/graphics/renderer.zig");
const picture_id = @import("picture_id.zig");
const kg = @import("verify/kitty_graphics.zig");
const Session = @import("session.zig").Session;
const SessionError = @import("session.zig").Error;

pub const Method = enum { inline_data, zlib, shared_memory };

/// What the user asked for.
pub const Request = enum {
    auto,
    inline_data,
    zlib,
    shm,

    pub fn parse(text: []const u8) ?Request {
        if (std.mem.eql(u8, text, "inline")) return .inline_data;
        const r = std.meta.stringToEnum(Request, text) orelse return null;
        return if (r == .inline_data) null else r;
    }
};

const shm_dir = "/dev/shm/";

/// One shared memory object holding a picture's bytes.
pub const Object = struct {
    path_buf: [96]u8,
    path_len: usize,

    /// Create an object only this user can read, containing `data`.
    pub fn create(io: Io, data: []const u8) !Object {
        // A new name each time; `exclusive` refuses one that already exists.
        const serial = next_serial.fetchAdd(1, .monotonic);
        var o: Object = .{ .path_buf = undefined, .path_len = 0 };
        const path = try std.fmt.bufPrint(&o.path_buf, shm_dir ++ "util-terminal-{d}-{d}-{d}", .{ std.os.linux.getpid(), picture_id.forThisRun(io), serial });
        o.path_len = path.len;
        const file = try Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        errdefer o.remove(io);
        defer file.close(io);
        try file.writeStreamingAll(io, data);
        return o;
    }

    /// The name the terminal passes to `shm_open`: "/name".
    pub fn name(o: *const Object) []const u8 {
        return o.path_buf[shm_dir.len - 1 .. o.path_len];
    }

    /// Unlink the object. It is usually gone already, which is fine.
    pub fn remove(o: *const Object, io: Io) void {
        Io.Dir.deleteFileAbsolute(io, o.path_buf[0..o.path_len]) catch {};
    }
};

var next_serial: std.atomic.Value(u32) = .init(0);

/// `data` as a zlib stream (RFC 1950). The caller frees the result. The
/// fastest level: pictures are sent once, and time matters more than size.
pub fn compress(gpa: Allocator, data: []const u8) Allocator.Error![]u8 {
    const flate = std.compress.flate;
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const state = try gpa.create(flate.Compress);
    defer gpa.destroy(state);
    var out: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer out.deinit();
    // The only way these writers fail is by running out of memory.
    state.* = flate.Compress.init(&out.writer, window, .zlib, .fastest) catch return error.OutOfMemory;
    state.writer.writeAll(data) catch return error.OutOfMemory;
    state.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// RGBA pixels made ready for `method`. `image` borrows from this value (and
/// from the input for inline data): release it only after the terminal has
/// answered.
pub const Prepared = struct {
    method: Method,
    width: u32,
    height: u32,
    rgba: []const u8,
    solid: bool = false,
    zipped: ?[]u8 = null,
    object: ?Object = null,

    /// Falls back to inline data if the method fails here (no memory, shared
    /// memory full).
    pub fn init(io: Io, gpa: Allocator, method: Method, width: u32, height: u32, rgba: []const u8) Prepared {
        var p: Prepared = .{ .method = .inline_data, .width = width, .height = height, .rgba = rgba };
        if (method == .inline_data) return p;
        p.solid = renderer.isOpaque(rgba);
        var rgb: ?[]u8 = null;
        defer if (rgb) |b| gpa.free(b);
        var bytes = rgba;
        if (p.solid) {
            rgb = gpa.alloc(u8, rgba.len / 4 * 3) catch return p;
            bytes = kitty.packRgb(rgb.?, rgba);
        }
        switch (method) {
            .zlib => p.zipped = compress(gpa, bytes) catch return p,
            .shared_memory => p.object = Object.create(io, bytes) catch return p,
            .inline_data => unreachable,
        }
        p.method = method;
        return p;
    }

    pub fn image(p: *const Prepared) renderer.Image {
        const data: []const u8 = switch (p.method) {
            .inline_data => return .{ .rgba = .{ .width = p.width, .height = p.height, .data = p.rgba } },
            .zlib => p.zipped.?,
            .shared_memory => p.object.?.name(),
        };
        return .{ .prepared = .{ .width = p.width, .height = p.height, .data = data, .opaque_rgb = p.solid, .zlib = p.method == .zlib, .shared_memory = p.method == .shared_memory } };
    }

    pub fn deinit(p: *Prepared, io: Io, gpa: Allocator) void {
        if (p.zipped) |z| gpa.free(z);
        if (p.object) |*o| o.remove(io);
        p.* = undefined;
    }
};

/// Side of the square picture the queries load: big enough that a terminal
/// which ignored `o=z` or `t=s` would find the payload far too short for it.
const probe_side = 8;
const probe_pixels: [probe_side * probe_side * 3]u8 = @splat(0);
const zlib_query_id: u32 = 7004;
const shm_query_id: u32 = 7005;

fn query(session: *Session, o: kg.Options, payload: []const u8, id: u32, zlib: bool, medium: kitty.Medium) SessionError!kg.Result {
    var req: [512]u8 = undefined;
    var w = Io.Writer.fixed(&req);
    kitty.writeImage(&w, payload, .{
        .format = .rgb,
        .width = probe_side,
        .height = probe_side,
        .action = .query,
        .id = id,
        .quiet = false,
        .zlib = zlib,
        .medium = medium,
        .passthrough = o.mode,
    }) catch unreachable;
    var buf: [1024]u8 = undefined;
    const reply = (try kg.exchange(session, w.buffered(), o, id, null, &buf)) orelse return .{ .outcome = .no_reply };
    // The message is not kept: it lives in `buf`.
    return if (reply.ok) .{ .outcome = .pass } else .{ .outcome = .fail, .message = "the terminal could not load the picture" };
}

/// Does the terminal load zlib compressed pixels?
pub fn queryZlib(session: *Session, gpa: Allocator, o: kg.Options) (SessionError || Allocator.Error)!kg.Result {
    const packed_probe = try compress(gpa, &probe_pixels);
    defer gpa.free(packed_probe);
    return query(session, o, packed_probe, zlib_query_id, true, .direct);
}

/// Does the terminal read pixels from our shared memory?
pub fn querySharedMemory(session: *Session, o: kg.Options) SessionError!kg.Result {
    const object = Object.create(session.io, &probe_pixels) catch
        return .{ .outcome = .skipped, .message = "cannot create a shared memory object" };
    defer object.remove(session.io);
    return query(session, o, object.name(), shm_query_id, false, .shared_memory);
}

/// What the situation allows trying. Shared memory needs replies in order, to
/// know when an object may be removed, so never through a multiplexer; it is
/// pointless over SSH. Compression is worth its time only on a remote link.
pub fn candidate(request: Request, ssh: bool, ordered_replies: bool) Method {
    return switch (request) {
        .inline_data => .inline_data,
        .zlib => .zlib,
        .shm => .shared_memory,
        .auto => if (!ordered_replies) .inline_data else if (ssh) .zlib else .shared_memory,
    };
}

/// The method to use: `candidate`, if the terminal answers its query well.
/// Null when the user asked for one that cannot be used; `auto` falls back to
/// inline data instead.
pub fn choose(session: *Session, gpa: Allocator, request: Request, ssh: bool, ordered_replies: bool, idle_timeout_ms: i32) SessionError!?Method {
    const want = candidate(request, ssh, ordered_replies);
    if (want == .inline_data) return .inline_data;
    const o: kg.Options = .{ .idle_timeout_ms = idle_timeout_ms };
    const ok = ordered_replies and switch (want) {
        .zlib => (queryZlib(session, gpa, o) catch |e| switch (e) {
            error.OutOfMemory => kg.Result{ .outcome = .skipped },
            else => |se| return se,
        }).outcome == .pass,
        .shared_memory => (try querySharedMemory(session, o)).outcome == .pass,
        .inline_data => unreachable,
    };
    if (ok) return want;
    return if (request == .auto) .inline_data else null;
}

/// For pictures that are mostly flat colour, such as pages of text: where
/// `auto` settled on inline data, use zlib if the terminal takes it. A page
/// shrinks to a few percent, which is far less to send and for the terminal to
/// read, even on this machine (dkconsole takes no shared memory).
pub fn orCompressed(session: *Session, gpa: Allocator, method: Method, idle_timeout_ms: i32) SessionError!Method {
    if (method != .inline_data) return method;
    const r = queryZlib(session, gpa, .{ .idle_timeout_ms = idle_timeout_ms }) catch |e| switch (e) {
        error.OutOfMemory => return method,
        else => |se| return se,
    };
    return if (r.outcome == .pass) .zlib else method;
}

/// `choose` for a command that has no session open: one is opened only if
/// there is something to ask. Null as for `choose`.
pub fn chooseOnTerminal(io: Io, gpa: Allocator, request: Request, ssh: bool, ordered_replies: bool, idle_timeout_ms: i32) SessionError!?Method {
    if (candidate(request, ssh, ordered_replies) == .inline_data) return .inline_data;
    const fallback: ?Method = if (request == .auto) .inline_data else null;
    if (!ordered_replies) return fallback;
    var session = Session.open(io) catch return fallback;
    defer session.close();
    return choose(&session, gpa, request, ssh, ordered_replies, idle_timeout_ms);
}

/// Ask the terminal whether it refused picture `id`. Null if it accepted it
/// (or cannot be asked); otherwise its reason, which may be empty, copied into
/// `out` with control bytes replaced: it is untrusted terminal output.
pub fn refusal(io: Io, id: u32, idle_timeout_ms: i32, out: []u8) ?[]const u8 {
    var session = Session.open(io) catch return null;
    defer session.close();
    var buf: [1024]u8 = undefined;
    const r = (kg.pictureReply(&session, id, idle_timeout_ms, &buf) catch return null) orelse return null;
    if (r.ok) return null;
    const n = @min(r.message.len, out.len);
    for (r.message[0..n], out[0..n]) |b, *o| o.* = if (b < 0x20 or b == 0x7f) '?' else b;
    return out[0..n];
}

test "candidate: shared memory locally, zlib over SSH, inline when replies are not in order" {
    const t = std.testing;
    try t.expectEqual(Method.shared_memory, candidate(.auto, false, true));
    try t.expectEqual(Method.zlib, candidate(.auto, true, true));
    try t.expectEqual(Method.inline_data, candidate(.auto, false, false));
    try t.expectEqual(Method.inline_data, candidate(.inline_data, true, true));
    try t.expectEqual(Method.shared_memory, candidate(.shm, true, false));
}

test "Request.parse takes the documented words only" {
    const t = std.testing;
    try t.expectEqual(Request.inline_data, Request.parse("inline").?);
    try t.expectEqual(Request.shm, Request.parse("shm").?);
    try t.expectEqual(Request.zlib, Request.parse("zlib").?);
    try t.expectEqual(Request.auto, Request.parse("auto").?);
    try t.expect(Request.parse("inline_data") == null);
    try t.expect(Request.parse("file") == null);
}

test "compress makes a zlib stream that inflates to the input" {
    const t = std.testing;
    const data = try t.allocator.alloc(u8, 200_000);
    defer t.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i / 700);
    const z = try compress(t.allocator, data);
    defer t.allocator.free(z);
    try t.expect(z.len < data.len / 10);
    try t.expectEqual(@as(u8, 0x78), z[0]); // zlib header: deflate, 32 KiB window

    var in: Io.Reader = .fixed(z);
    const window = try t.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer t.allocator.free(window);
    var inflate: std.compress.flate.Decompress = .init(&in, .zlib, window);
    const back = try inflate.reader.allocRemaining(t.allocator, .unlimited);
    defer t.allocator.free(back);
    try t.expectEqualSlices(u8, data, back);
}

test "a shared memory object holds the data under a slash name and can be removed twice" {
    const t = std.testing;
    const io = t.io;
    const o = Object.create(io, "pixels") catch return error.SkipZigTest; // no /dev/shm
    defer o.remove(io);
    try t.expect(o.name()[0] == '/' and std.mem.indexOfScalar(u8, o.name()[1..], '/') == null);
    var buf: [16]u8 = undefined;
    const got = try Io.Dir.cwd().readFile(io, o.path_buf[0..o.path_len], &buf);
    try t.expectEqualStrings("pixels", got);
    o.remove(io);
    try t.expectError(error.FileNotFound, Io.Dir.cwd().readFile(io, o.path_buf[0..o.path_len], &buf));
}
