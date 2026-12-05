// SPDX-License-Identifier: GPL-2.0-or-later
//! Functional checks of the Kitty graphics protocol: each feature is exercised
//! on the terminal and the terminal's reply decides the result. This is
//! different from detection, which only asks whether the protocol is there.
//!
//! Every check leaves the terminal as it found it (the images it created are
//! deleted again) and never draws anything visible.

const std = @import("std");
const Io = std.Io;
const kitty = @import("../../protocol/graphics/kitty.zig");
const passthrough = @import("../../protocol/common/passthrough.zig");
const queries = @import("../../protocol/csi/queries.zig");
const reply = @import("../../protocol/common/reply.zig");
const probe = @import("../detection/probe.zig");
const format = @import("../../media/image/format.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;

pub const Outcome = enum {
    /// The terminal accepted the command and said so.
    pass,
    /// The terminal replied with an error.
    fail,
    /// The terminal did not reply to the command.
    no_reply,
    /// Not run because a check it depends on did not pass.
    skipped,
};

pub const Result = struct {
    outcome: Outcome,
    /// The terminal's message (`OK`, or an error text). Untrusted bytes that
    /// borrow from the caller's buffer; empty when there was no reply.
    message: []const u8 = "",
};

pub const Options = struct {
    mode: passthrough.Mode = .none,
    /// Longest silence tolerated while waiting for a reply.
    idle_timeout_ms: i32 = 500,
};

/// Id used by the checks; distinct from the detection query's id.
pub const check_id: u32 = 7001;

/// Send `request` (already complete, including any passthrough wrapping) and
/// return the reply to image `id`, or null if none arrives. Outside a
/// multiplexer a trailing DA1 query ends the wait as soon as the terminal has
/// processed the command, because replies come back in order, and its reply
/// is always consumed; inside tmux the
/// reply may arrive after tmux's own DA1 answer, so only the idle timeout
/// ends the wait.
fn exchange(session: *Session, request: []const u8, o: Options, id: u32, placement: ?u32, buf: []u8) SessionError!?kitty.Reply {
    try session.write(request);
    const sentinel = o.mode == .none;
    if (sentinel) try session.write(queries.da1_request);
    var len: usize = 0;
    while (len < buf.len) {
        // With a sentinel, read until its reply: it is the last thing sent, so
        // nothing of this exchange may be left over to confuse the next one.
        if (sentinel) {
            if (probe.complete(buf[0..len])) return findReply(buf[0..len], id, placement);
        } else if (findReply(buf[0..len], id, placement)) |r| return r;
        const n = try session.read(buf[len..], o.idle_timeout_ms);
        if (n == 0) break;
        len += n;
    }
    return findReply(buf[0..len], id, placement);
}

fn findReply(bytes: []const u8, id: u32, placement: ?u32) ?kitty.Reply {
    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .apc => |body| if (kitty.parseReply(body)) |r| {
            if (r.id == id and (placement == null or r.placement == placement)) return r;
        },
        else => {},
    };
    return null;
}

fn result(r: ?kitty.Reply) Result {
    const got = r orelse return .{ .outcome = .no_reply };
    return .{ .outcome = if (got.ok) .pass else .fail, .message = got.message };
}

/// Transmit a small PNG without displaying it (`a=t`) and wait for the
/// terminal to accept it. Leaves the image stored; `deleteCheckImage` removes
/// it.
pub fn transmit(session: *Session, o: Options, buf: []u8) SessionError!Result {
    return transmitId(session, o, buf, check_id);
}

fn transmitId(session: *Session, o: Options, buf: []u8, id: u32) SessionError!Result {
    var req_buf: [2048]u8 = undefined;
    var w = Io.Writer.fixed(&req_buf);
    kitty.writeImage(&w, format.sample_png, .{
        .format = .png,
        .action = .transmit,
        .id = id,
        .quiet = false,
        .passthrough = o.mode,
    }) catch unreachable;
    return result(try exchange(session, w.buffered(), o, id, null, buf));
}

/// Placement ids used by the checks.
pub const place_id: u32 = 1;
pub const crop_id: u32 = 2;

/// Place the stored image at the cursor, one cell wide and high, without
/// moving the cursor, and wait for the terminal to accept it. Must follow a
/// passing `transmit`. The placement shows for an instant until
/// `deleteCheckImage` removes it.
pub fn place(session: *Session, o: Options, buf: []u8) SessionError!Result {
    return placeWith(session, o, buf, check_id, .{ .placement_id = place_id, .columns = 1, .rows = 1, .quiet = false }, place_id);
}

/// As `place`, showing only the top-left pixel of the image.
pub fn placeCropped(session: *Session, o: Options, buf: []u8) SessionError!Result {
    return placeWith(session, o, buf, check_id, .{
        .placement_id = crop_id,
        .columns = 1,
        .rows = 1,
        .crop = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
        .quiet = false,
    }, crop_id);
}

fn placeWith(session: *Session, o: Options, buf: []u8, id: u32, p: kitty.Placement, pid: ?u32) SessionError!Result {
    var req_buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&req_buf);
    kitty.writePlace(&w, id, p, o.mode) catch unreachable;
    return result(try exchange(session, w.buffered(), o, id, pid, buf));
}

/// An id the checks never transmit.
pub const missing_id: u32 = 7002;

/// A check that passes when the terminal rejects the command: an accepted
/// command is a failure, an error reply is the expected answer.
fn expectRejected(r: Result) Result {
    return switch (r.outcome) {
        .fail => .{ .outcome = .pass, .message = r.message },
        .pass => .{ .outcome = .fail, .message = "the terminal accepted a command it should have rejected" },
        .no_reply, .skipped => r,
    };
}

/// Control for the delete check: placing an image that was never transmitted
/// must be rejected. A terminal that answers `OK` to everything fails here,
/// which keeps the delete check below meaningful.
pub fn placeUnknown(session: *Session, o: Options, buf: []u8) SessionError!Result {
    return expectRejected(try placeWith(session, o, buf, missing_id, .{ .columns = 1, .rows = 1, .quiet = false }, null));
}

/// Second image id, for the multiple-images check.
pub const second_id: u32 = 7003;

/// Two images stored at once: store a second image, place both, delete the
/// second, and require the first to still be placeable (deleting one image
/// must not disturb another). Needs the first image stored by `transmit`.
/// Returns the first step that did not pass, or a pass.
pub fn multipleImages(session: *Session, o: Options, buf: []u8) SessionError!Result {
    const stored = try transmitId(session, o, buf, second_id);
    if (stored.outcome != .pass) return stored;
    const both = [_]u32{ check_id, second_id };
    for (both) |id| {
        const r = try placeWith(session, o, buf, id, .{ .placement_id = place_id, .columns = 1, .rows = 1, .quiet = false }, place_id);
        if (r.outcome != .pass) return r;
    }
    try deleteId(session, o, second_id);
    const first_still = try placeWith(session, o, buf, check_id, .{ .placement_id = crop_id, .columns = 1, .rows = 1, .quiet = false }, crop_id);
    if (first_still.outcome != .pass) return first_still;
    // The deleted one must be gone, so the test is not passing by accident.
    return expectRejected(try placeWith(session, o, buf, second_id, .{ .columns = 1, .rows = 1, .quiet = false }, null));
}

/// Delete the stored image by id (`a=d,d=I`), then try to place it: the
/// terminal must now reject the placement because the image is gone. The
/// delete itself gets no reply, so its effect is observed this way.
pub fn deleteThenPlace(session: *Session, o: Options, buf: []u8) SessionError!Result {
    try deleteCheckImage(session, o);
    return expectRejected(try placeWith(session, o, buf, check_id, .{ .columns = 1, .rows = 1, .quiet = false }, null));
}

/// Remove the image stored by the checks (no reply wanted).
pub fn deleteCheckImage(session: *Session, o: Options) SessionError!void {
    try deleteId(session, o, check_id);
}

fn deleteId(session: *Session, o: Options, id: u32) SessionError!void {
    var req_buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&req_buf);
    kitty.writeDeleteImage(&w, id, true, o.mode) catch unreachable;
    try session.write(w.buffered());
}

test "findReply matches only the wanted id" {
    const t = std.testing;
    const bytes = "\x1b_Gi=5;OK\x1b\\\x1b_Gi=7001;ENOENT:gone\x1b\\";
    const r = findReply(bytes, 7001, null).?;
    try t.expect(!r.ok);
    try t.expectEqualStrings("ENOENT:gone", r.message);
    try t.expect(findReply(bytes, 9, null) == null);
    try t.expect(findReply("\x1b[?62c", 5, null) == null);
}

test "result maps replies to outcomes" {
    const t = std.testing;
    try t.expectEqual(Outcome.no_reply, result(null).outcome);
    try t.expectEqual(Outcome.pass, result(kitty.parseReply("Gi=1;OK")).outcome);
    try t.expectEqual(Outcome.fail, result(kitty.parseReply("Gi=1;EINVAL:bad")).outcome);
}

test "findReply distinguishes placements of the same image" {
    const t = std.testing;
    const bytes = "\x1b_Gi=7001,p=1;OK\x1b\\\x1b_Gi=7001,p=2;EINVAL:bad crop\x1b\\";
    try t.expect(findReply(bytes, 7001, 1).?.ok);
    try t.expect(!findReply(bytes, 7001, 2).?.ok);
    try t.expect(findReply(bytes, 7001, 3) == null);
}

test "expectRejected inverts pass and fail only" {
    const t = std.testing;
    try t.expectEqual(Outcome.pass, expectRejected(.{ .outcome = .fail, .message = "ENOENT" }).outcome);
    try t.expectEqual(Outcome.fail, expectRejected(.{ .outcome = .pass, .message = "OK" }).outcome);
    try t.expectEqual(Outcome.no_reply, expectRejected(.{ .outcome = .no_reply }).outcome);
    try t.expectEqual(Outcome.skipped, expectRejected(.{ .outcome = .skipped }).outcome);
}
