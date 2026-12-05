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
/// processed the command, because replies come back in order; inside tmux the
/// reply may arrive after tmux's own DA1 answer, so only the idle timeout
/// ends the wait.
fn exchange(session: *Session, request: []const u8, o: Options, id: u32, buf: []u8) SessionError!?kitty.Reply {
    try session.write(request);
    const sentinel = o.mode == .none;
    if (sentinel) try session.write(queries.da1_request);
    var len: usize = 0;
    while (len < buf.len) {
        if (findReply(buf[0..len], id)) |r| return r;
        if (sentinel and probe.complete(buf[0..len])) return null;
        const n = try session.read(buf[len..], o.idle_timeout_ms);
        if (n == 0) return null;
        len += n;
    }
    return findReply(buf[0..len], id);
}

fn findReply(bytes: []const u8, id: u32) ?kitty.Reply {
    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .apc => |body| if (kitty.parseReply(body)) |r| {
            if (r.id == id) return r;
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
    var req_buf: [2048]u8 = undefined;
    var w = Io.Writer.fixed(&req_buf);
    kitty.writeImage(&w, format.sample_png, .{
        .format = .png,
        .action = .transmit,
        .id = check_id,
        .quiet = false,
        .passthrough = o.mode,
    }) catch unreachable;
    return result(try exchange(session, w.buffered(), o, check_id, buf));
}

/// Remove the image stored by the checks (no reply wanted).
pub fn deleteCheckImage(session: *Session, o: Options) SessionError!void {
    var req_buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&req_buf);
    kitty.writeDeleteImage(&w, check_id, true, o.mode) catch unreachable;
    try session.write(w.buffered());
}

test "findReply matches only the wanted id" {
    const t = std.testing;
    const bytes = "\x1b_Gi=5;OK\x1b\\\x1b_Gi=7001;ENOENT:gone\x1b\\";
    const r = findReply(bytes, 7001).?;
    try t.expect(!r.ok);
    try t.expectEqualStrings("ENOENT:gone", r.message);
    try t.expect(findReply(bytes, 9) == null);
    try t.expect(findReply("\x1b[?62c", 5) == null);
}

test "result maps replies to outcomes" {
    const t = std.testing;
    try t.expectEqual(Outcome.no_reply, result(null).outcome);
    try t.expectEqual(Outcome.pass, result(kitty.parseReply("Gi=1;OK")).outcome);
    try t.expectEqual(Outcome.fail, result(kitty.parseReply("Gi=1;EINVAL:bad")).outcome);
}
