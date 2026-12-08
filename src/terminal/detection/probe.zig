// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Capability probe: the bytes to send and the interpretation of what comes
//! back. Pure functions over byte slices, so everything here is unit-testable
//! with canned terminal replies and needs no terminal.
//!
//! The batch is sent in one write and ends with a DA1 query. Terminals answer
//! in order, and every terminal answers DA1, so its reply tells us that all
//! earlier queries have had their chance to be answered.

const std = @import("std");
const reply = @import("../../protocol/common/reply.zig");
const queries = @import("../../protocol/csi/queries.zig");
const kitty = @import("../../protocol/graphics/kitty.zig");
const passthrough = @import("../../protocol/common/passthrough.zig");
const format = @import("../../media/image/format.zig");
const caps = @import("../capabilities.zig");
const Status = caps.Status;

/// DEC private modes asked about with DECRQM.
const mode_numbers = .{ 2004, 1004, 1006, 2026, 2027 };

/// Id of the PNG query; its reply says whether the terminal decodes PNG data.
pub const png_query_id: u32 = 32;

/// A query (`a=q`) carrying a tiny PNG (`f=100`): nothing is shown or stored.
pub const png_query_request: []const u8 = blk: {
    const png = format.sample_png;
    var enc: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&enc, png);
    break :blk "\x1b_Gi=32,a=q,t=d,f=100;" ++ b64[0..].* ++ "\x1b\\";
};

/// The whole query batch, DA1 last.
pub const request: []const u8 = queries.xtversion_request ++
    queries.kitty_keyboard_request ++
    kitty.query_request ++
    png_query_request ++
    blk: {
        var s: []const u8 = "";
        for (mode_numbers) |m| s = s ++ queries.decrqm(m);
        break :blk s;
    } ++
    queries.da1_request;

/// The query batch for a session of kind `mode`, written into `buf` (512 bytes
/// is enough). Inside tmux the Kitty graphics query is wrapped so that it
/// reaches the terminal outside tmux; everything else is answered by tmux
/// itself, so the answers describe tmux. DA1 stays last.
pub fn requestFor(buf: []u8, mode: passthrough.Mode) []const u8 {
    if (mode == .none) return request;
    var w = std.Io.Writer.fixed(buf);
    w.writeAll(queries.xtversion_request ++ queries.kitty_keyboard_request) catch unreachable;
    passthrough.write(&w, mode, kitty.query_request) catch unreachable;
    passthrough.write(&w, mode, png_query_request) catch unreachable;
    inline for (mode_numbers) |m| w.writeAll(queries.decrqm(m)) catch unreachable;
    w.writeAll(queries.da1_request) catch unreachable;
    return w.buffered();
}

/// True once `bytes` contain the reply to the Kitty graphics query.
pub fn hasGraphicsReply(bytes: []const u8) bool {
    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .apc => |body| if (kitty.parseQueryReply(body) != null) return true,
        else => {},
    };
    return false;
}

/// True once `bytes` contain the reply to the PNG query.
pub fn hasPngReply(bytes: []const u8) bool {
    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .apc => |body| if (kitty.parseQueryReplyFor(body, png_query_id) != null) return true,
        else => {},
    };
    return false;
}

/// True once `bytes` contain the DA1 reply that ends the batch.
pub fn complete(bytes: []const u8) bool {
    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .csi => |c| if (queries.parseDa1(c) != null) return true,
        else => {},
    };
    return false;
}

/// Interpret everything received. `hints` are copied into the result.
pub fn interpret(bytes: []const u8, hints: caps.Hints) caps.Capabilities {
    var out: caps.Capabilities = .{ .hints = hints };
    var da1: ?queries.Da1 = null;
    var kitty_gfx: ?kitty.QueryResult = null;
    var png_gfx: ?kitty.QueryResult = null;
    var kbd: ?u32 = null;
    var modes: [mode_numbers.len]?queries.ModeState = @splat(null);

    var s = reply.Scanner.init(bytes);
    while (s.next()) |item| switch (item) {
        .csi => |c| {
            if (queries.parseDa1(c)) |d| {
                da1 = d;
            } else if (queries.parseKittyKeyboard(c)) |f| {
                kbd = f;
            } else if (queries.parseDecrpm(c)) |m| {
                inline for (mode_numbers, 0..) |n, i| if (m.mode == n) {
                    modes[i] = m.state;
                };
            }
        },
        .dcs => |body| if (queries.parseXtversion(body)) |v| out.setVersion(v),
        .apc => |body| if (kitty.parseQueryReply(body)) |r| {
            kitty_gfx = r;
        } else if (kitty.parseQueryReplyFor(body, png_query_id)) |r| {
            png_gfx = r;
        },
        else => {},
    };

    out.answered = da1 != null;
    // Silence is only evidence once the end-of-batch reply has arrived.
    const silent: Status = if (out.answered) .unsupported else .unknown;

    // Inside tmux the query only gets through when tmux's `allow-passthrough`
    // is on, so silence there says nothing about the terminal outside.
    const gfx_silent: Status = if (hints.multiplexer == .tmux) .unknown else silent;
    out.graphics.kitty = if (kitty_gfx) |r| (if (r == .ok) .verified else .unsupported) else gfx_silent;
    out.graphics.kitty_png = if (png_gfx) |r| (if (r == .ok) .verified else .unsupported) else gfx_silent;
    out.graphics.sixel = if (da1) |d| (if (d.has(queries.da1_sixel)) .supported else .unsupported) else .unknown;

    if (kbd) |f| {
        out.keyboard.kitty = .supported;
        out.keyboard.kitty_flags = f;
    } else out.keyboard.kitty = silent;

    out.modes.bracketed_paste = modeStatus(modes[0]);
    out.modes.focus_events = modeStatus(modes[1]);
    out.modes.sgr_mouse = modeStatus(modes[2]);
    out.modes.synchronized_output = modeStatus(modes[3]);
    out.modes.grapheme_clustering = modeStatus(modes[4]);
    return out;
}

/// A mode the terminal did not answer about is `unknown`, not `unsupported`:
/// real terminals support modes (Konsole: bracketed paste, mouse, focus) while
/// ignoring DECRQM. Only an explicit "not recognised" reply is `unsupported`.
fn modeStatus(state: ?queries.ModeState) Status {
    const s = state orelse return .unknown;
    return if (s.recognized()) .supported else .unsupported;
}

test "request is one batch ending in DA1" {
    const t = std.testing;
    try t.expect(std.mem.endsWith(u8, request, "\x1b[c"));
    try t.expect(std.mem.startsWith(u8, request, "\x1b[>q"));
    try t.expect(std.mem.indexOf(u8, request, "\x1b[?2026$p") != null);
    try t.expect(std.mem.indexOf(u8, request, "a=q") != null);
}

test "complete only after DA1" {
    const t = std.testing;
    try t.expect(!complete(""));
    try t.expect(!complete("\x1b[?0u\x1b[?2004;2$y"));
    try t.expect(!complete("\x1b[?62;4")); // truncated
    try t.expect(complete("\x1b[?0u\x1b[?62;4c"));
}

// Canned reply of a terminal that implements everything we ask about.
const full_reply = "\x1bP>|kitty(0.40.1)\x1b\\" ++
    "\x1b[?0u" ++
    "\x1b_Gi=31;OK\x1b\\" ++
    "\x1b[?2004;2$y\x1b[?1004;2$y\x1b[?1006;2$y\x1b[?2026;2$y\x1b[?2027;2$y" ++
    "\x1b[?62;4c";

test "full-featured terminal" {
    const t = std.testing;
    const c = interpret(full_reply, .{});
    try t.expect(c.answered);
    try t.expectEqualStrings("kitty(0.40.1)", c.version().?);
    try t.expectEqual(Status.verified, c.graphics.kitty);
    try t.expectEqual(Status.supported, c.graphics.sixel);
    try t.expectEqual(Status.supported, c.keyboard.kitty);
    try t.expectEqual(Status.supported, c.modes.synchronized_output);
    try t.expectEqual(Status.supported, c.modes.bracketed_paste);
    try t.expectEqual(Status.unknown, c.graphics.iterm2);
}

test "terminal that only answers DA1" {
    const t = std.testing;
    const c = interpret("\x1b[?1;2c", .{});
    try t.expect(c.answered);
    try t.expect(c.version() == null);
    try t.expectEqual(Status.unsupported, c.graphics.kitty);
    try t.expectEqual(Status.unsupported, c.graphics.sixel);
    try t.expectEqual(Status.unsupported, c.keyboard.kitty);
    // Silence about a DEC mode proves nothing (Konsole ignores DECRQM).
    try t.expectEqual(Status.unknown, c.modes.synchronized_output);
}

test "no reply at all is unknown, never unsupported" {
    const t = std.testing;
    const c = interpret("", .{});
    try t.expect(!c.answered);
    try t.expectEqual(Status.unknown, c.graphics.kitty);
    try t.expectEqual(Status.unknown, c.graphics.sixel);
    try t.expectEqual(Status.unknown, c.modes.sgr_mouse);
}

test "mode reported as not recognised is explicitly unsupported" {
    const t = std.testing;
    const c = interpret("\x1b[?2026;0$y\x1b[?62c", .{});
    try t.expectEqual(Status.unsupported, c.modes.synchronized_output);
    try t.expectEqual(Status.unknown, c.modes.focus_events); // silent after DA1: not evidence
}

test "graphics error reply means unsupported" {
    const c = interpret("\x1b_Gi=31;EINVAL:nope\x1b\\\x1b[?62c", .{});
    try std.testing.expectEqual(Status.unsupported, c.graphics.kitty);
}

test "replies cut off mid-sequence leave results unknown" {
    const c = interpret("\x1b[?62;4", .{});
    try std.testing.expect(!c.answered);
    try std.testing.expectEqual(Status.unknown, c.graphics.sixel);
}

test "environment hints do not influence results" {
    const c = interpret("", .{ .term = "xterm-kitty", .term_program = "ghostty" });
    try std.testing.expectEqual(Status.unknown, c.graphics.kitty);
    try std.testing.expectEqualStrings("xterm-kitty", c.hints.term.?);
}

test "tmux: the graphics query is wrapped, the rest is not, DA1 is still last" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    const r = requestFor(&buf, .tmux);
    try t.expect(std.mem.indexOf(u8, r, "\x1bPtmux;\x1b\x1b_Gi=31") != null);
    try t.expect(std.mem.indexOf(u8, r, "\x1b_Gi=31") == null or std.mem.indexOf(u8, r, "\x1b\x1b_Gi=31") != null);
    try t.expect(std.mem.startsWith(u8, r, "\x1b[>q"));
    try t.expect(std.mem.endsWith(u8, r, "\x1b[c"));
    try t.expect(std.mem.indexOf(u8, r, "\x1b[?2026$p") != null);
    try t.expectEqualStrings(request, requestFor(&buf, .none));
}

test "tmux: the outside terminal's reply arrives after tmux's DA1 and still counts" {
    const t = std.testing;
    const hints: caps.Hints = .{ .multiplexer = .tmux };
    const early = "\x1bP>|tmux 3.6\x1b\\\x1b[?1;2;4c"; // tmux answered; Kitty has not yet
    try t.expect(complete(early));
    try t.expect(!hasGraphicsReply(early));
    try t.expectEqual(Status.unknown, interpret(early, hints).graphics.kitty); // passthrough may be off
    const late = early ++ "\x1b_Gi=31;OK\x1b\\";
    try t.expect(hasGraphicsReply(late));
    try t.expectEqual(Status.verified, interpret(late, hints).graphics.kitty);
    // Without tmux the same silence is a "no".
    try t.expectEqual(Status.unsupported, interpret(early, .{}).graphics.kitty);
}

test "the PNG query is part of the batch and its reply sets kitty_png" {
    const t = std.testing;
    try t.expect(std.mem.indexOf(u8, request, "\x1b_Gi=32,a=q,t=d,f=100;iVBORw0KGgo") != null);
    const ok = "\x1b_Gi=31;OK\x1b\\\x1b_Gi=32;OK\x1b\\\x1b[?62;4c";
    try t.expect(hasPngReply(ok));
    const c = interpret(ok, .{});
    try t.expectEqual(Status.verified, c.graphics.kitty);
    try t.expectEqual(Status.verified, c.graphics.kitty_png);
    // A terminal that takes raw pixels but not PNG answers the PNG query with an error.
    const no_png = "\x1b_Gi=31;OK\x1b\\\x1b_Gi=32;EINVAL:invalid data\x1b\\\x1b[?62;4c";
    const d = interpret(no_png, .{});
    try t.expectEqual(Status.verified, d.graphics.kitty);
    try t.expectEqual(Status.unsupported, d.graphics.kitty_png);
    // Silence after DA1 is also a no; before it, unknown.
    try t.expectEqual(Status.unsupported, interpret("\x1b_Gi=31;OK\x1b\\\x1b[?62;4c", .{}).graphics.kitty_png);
    try t.expectEqual(Status.unknown, interpret("", .{}).graphics.kitty_png);
}
