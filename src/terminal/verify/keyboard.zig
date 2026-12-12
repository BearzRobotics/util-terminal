// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Functional checks of keyboard and input-mode support: change the setting,
//! ask the terminal for its state, and require the state to have changed; then
//! put everything back as it was.
//!
//! Every request is followed by a DA1 query, whose reply ends the wait, so a
//! terminal that ignores a query costs no timeout. Inside a multiplexer these
//! checks talk to the multiplexer, which answers for itself.

const std = @import("std");
const queries = @import("../../protocol/csi/queries.zig");
const esc = @import("kitty").escape;
const reply = @import("kitty").reply;
const probe = @import("../detection/probe.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;
const Result = @import("result.zig").Result;

/// Send `request` and a DA1 query; return everything received up to and
/// including the DA1 reply, or null if that never arrived in time.
fn ask(session: *Session, idle_timeout_ms: i32, buf: []u8, request: []const u8) SessionError!?[]const u8 {
    try session.write(request);
    try session.write(queries.da1_request);
    var len: usize = 0;
    while (len < buf.len) {
        if (probe.complete(buf[0..len])) return buf[0..len];
        const n = try session.read(buf[len..], idle_timeout_ms);
        if (n == 0) return null;
        len += n;
    }
    return if (probe.complete(buf[0..len])) buf[0..len] else null;
}

fn flagsIn(bytes: []const u8) ?u32 {
    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .csi => |c| if (queries.parseKittyKeyboard(c)) |f| return f,
        else => {},
    };
    return null;
}

fn modeIn(bytes: []const u8, mode: u32) ?queries.ModeState {
    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .csi => |c| if (queries.parseDecrpm(c)) |m| {
            if (m.mode == mode) return m.state;
        },
        else => {},
    };
    return null;
}

/// Kitty keyboard protocol: push flags (`CSI > 1 u`), require the flags query
/// to report them, pop (`CSI < u`), require the previous flags back.
pub fn kittyKeyboardPushPop(session: *Session, idle_timeout_ms: i32, buf: []u8) SessionError!Result {
    const first = (try ask(session, idle_timeout_ms, buf, queries.kitty_keyboard_request)) orelse return .{ .outcome = .no_reply };
    const initial = flagsIn(first) orelse return .{ .outcome = .no_reply };

    // Interrupted between the push and the pop: the push is taken back.
    var popped_already = false;
    errdefer if (!popped_already) session.write(esc.CSI ++ "<u") catch {};
    const pushed = try ask(session, idle_timeout_ms, buf, esc.CSI ++ ">1u" ++ queries.kitty_keyboard_request);
    const after_push: ?u32 = if (pushed) |b| flagsIn(b) else null;
    // Always pop what was pushed, whatever the answer was.
    popped_already = true;
    const popped = try ask(session, idle_timeout_ms, buf, esc.CSI ++ "<u" ++ queries.kitty_keyboard_request);
    const after_pop: ?u32 = if (popped) |b| flagsIn(b) else null;

    const ap = after_push orelse return .{ .outcome = .no_reply };
    if (ap != 1) return .{ .outcome = .fail, .message = "the flags did not become 1 after a push" };
    const pp = after_pop orelse return .{ .outcome = .no_reply };
    if (pp != initial) return .{ .outcome = .fail, .message = "the flags were not restored after a pop" };
    return .{ .outcome = .pass };
}

/// Whether DEC private mode `mode` is on now; false if the terminal does not
/// say.
pub fn modeIsSet(session: *Session, idle_timeout_ms: i32, buf: []u8, comptime mode: u32) SessionError!bool {
    const answer = (try ask(session, idle_timeout_ms, buf, comptime queries.decrqm(mode))) orelse return false;
    const state = modeIn(answer, mode) orelse return false;
    return state == .set or state == .permanently_set;
}

/// DEC private mode `mode`: set it, require DECRQM to say set, reset it,
/// require DECRQM to say reset, then restore the original state.
pub fn modeSetReset(session: *Session, idle_timeout_ms: i32, buf: []u8, comptime mode: u32) SessionError!Result {
    const query = comptime queries.decrqm(mode);
    const set_seq = comptime std.fmt.comptimePrint(esc.CSI ++ "?{d}h", .{mode});
    const reset_seq = comptime std.fmt.comptimePrint(esc.CSI ++ "?{d}l", .{mode});

    const first = (try ask(session, idle_timeout_ms, buf, query)) orelse return .{ .outcome = .no_reply };
    const initial = modeIn(first, mode) orelse return .{ .outcome = .no_reply };
    if (!initial.recognized()) return .{ .outcome = .fail, .message = "the terminal does not recognise the mode" };
    // Interrupted while it is set or reset: it goes back to how it was found.
    var restored = false;
    errdefer if (!restored) session.write(switch (initial) {
        .set, .permanently_set => set_seq,
        else => reset_seq,
    }) catch {};

    const on = try ask(session, idle_timeout_ms, buf, set_seq ++ query);
    const on_state: ?queries.ModeState = if (on) |b| modeIn(b, mode) else null;
    const off = try ask(session, idle_timeout_ms, buf, reset_seq ++ query);
    const off_state: ?queries.ModeState = if (off) |b| modeIn(b, mode) else null;
    // Put it back as it was found.
    restored = true;
    switch (initial) {
        .set, .permanently_set => try session.write(set_seq),
        else => {},
    }

    const s1 = on_state orelse return .{ .outcome = .no_reply };
    if (s1 != .set and s1 != .permanently_set) return .{ .outcome = .fail, .message = "the mode did not read back as set" };
    const s2 = off_state orelse return .{ .outcome = .no_reply };
    if (s2 != .reset and s2 != .permanently_reset) return .{ .outcome = .fail, .message = "the mode did not read back as reset" };
    return .{ .outcome = .pass };
}

test "flagsIn and modeIn pick the right reply out of a mixed stream" {
    const t = std.testing;
    const bytes = "\x1b[?2004;2$y\x1b[?1004;1$y\x1b[?5u\x1b[?62c";
    try t.expectEqual(@as(?u32, 5), flagsIn(bytes));
    try t.expectEqual(queries.ModeState.set, modeIn(bytes, 1004).?);
    try t.expectEqual(queries.ModeState.reset, modeIn(bytes, 2004).?);
    try t.expect(modeIn(bytes, 2026) == null);
    try t.expect(flagsIn("\x1b[?62c") == null);
}
