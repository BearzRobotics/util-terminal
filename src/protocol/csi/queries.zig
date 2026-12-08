// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Encoders and reply parsers for the CSI/DCS queries used by capability
//! detection.
//!
//! References (consulted as upstream documentation; see docs/protocols/detection.md
//! for the verification status of each item):
//!   - xterm "Control Sequences" (ctlseqs): DA1 `CSI c`, XTVERSION `CSI > q`,
//!     DECRQM `CSI ? Ps $ p` / DECRPM `CSI ? Ps ; Pm $ y`.
//!   - Kitty keyboard protocol: query `CSI ? u`, reply `CSI ? flags u`.

const std = @import("std");
const esc = @import("../common/escape.zig");
const reply = @import("../common/reply.zig");

/// Primary Device Attributes request. Every terminal that answers anything
/// answers this one, so it is sent last and its reply marks the end of the
/// batch (a "sentinel").
pub const da1_request = esc.CSI ++ "c";
/// XTVERSION request.
pub const xtversion_request = esc.CSI ++ ">q";
/// Kitty keyboard protocol: ask for the current progressive-enhancement flags.
pub const kitty_keyboard_request = esc.CSI ++ "?u";

/// DECRQM request for DEC private mode `mode`, as a comptime string.
pub fn decrqm(comptime mode: u32) []const u8 {
    return std.fmt.comptimePrint(esc.CSI ++ "?{d}$p", .{mode});
}

/// Primary Device Attributes reply: `CSI ? Ps ; ... c`.
pub const Da1 = struct {
    /// Attribute parameters (the first is the terminal class, e.g. 62 = VT220).
    attrs: [16]u32 = undefined,
    len: usize = 0,

    pub fn has(d: *const Da1, attr: u32) bool {
        for (d.attrs[0..d.len]) |a| if (a == attr) return true;
        return false;
    }
};

/// DA1 attribute 4: Sixel graphics (DEC STD 070 / xterm ctlseqs).
pub const da1_sixel: u32 = 4;

pub fn parseDa1(c: reply.Csi) ?Da1 {
    if (c.final != 'c' or c.intermediates.len != 0) return null;
    if (c.params.len == 0 or c.params[0] != '?') return null;
    var d: Da1 = .{};
    const got = reply.parseParams(c.params[1..], &d.attrs) orelse return null;
    d.len = got.len;
    return d;
}

/// DECRPM state of a mode (the `Pm` value).
pub const ModeState = enum(u8) {
    not_recognized = 0,
    set = 1,
    reset = 2,
    permanently_set = 3,
    permanently_reset = 4,

    /// True when the terminal recognises the mode at all.
    pub fn recognized(s: ModeState) bool {
        return s != .not_recognized;
    }
};

pub const ModeReply = struct { mode: u32, state: ModeState };

pub fn parseDecrpm(c: reply.Csi) ?ModeReply {
    if (c.final != 'y' or !std.mem.eql(u8, c.intermediates, "$")) return null;
    if (c.params.len == 0 or c.params[0] != '?') return null;
    var p: [2]u32 = undefined;
    const got = reply.parseParams(c.params[1..], &p) orelse return null;
    if (got.len != 2 or got[1] > 4) return null;
    return .{ .mode = got[0], .state = @fromBackingInt(@intCast(got[1])) };
}

/// Cursor position report (`CSI row ; col R`), the answer to `CSI 6n`.
pub const cursor_position_request = esc.CSI ++ "6n";

pub const Cursor = struct { row: u32, col: u32 };

pub fn parseCursorPosition(c: reply.Csi) ?Cursor {
    if (c.final != 'R' or c.intermediates.len != 0) return null;
    if (c.params.len == 0 or c.params[0] == '?') return null;
    var p: [2]u32 = undefined;
    const got = reply.parseParams(c.params, &p) orelse return null;
    if (got.len != 2 or got[0] == 0 or got[1] == 0) return null;
    return .{ .row = got[0], .col = got[1] };
}

/// Kitty keyboard reply: `CSI ? flags u`. Returns the flag bits.
pub fn parseKittyKeyboard(c: reply.Csi) ?u32 {
    if (c.final != 'u' or c.intermediates.len != 0) return null;
    if (c.params.len == 0 or c.params[0] != '?') return null;
    var p: [1]u32 = undefined;
    const got = reply.parseParams(c.params[1..], &p) orelse return null;
    if (got.len != 1) return null;
    return got[0];
}

/// XTVERSION reply body (`>|name(version)`): returns `name(version)`.
pub fn parseXtversion(dcs_body: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, dcs_body, ">|")) return null;
    return dcs_body[2..];
}

test "requests encode as documented" {
    const t = std.testing;
    try t.expectEqualStrings("\x1b[c", da1_request);
    try t.expectEqualStrings("\x1b[>q", xtversion_request);
    try t.expectEqualStrings("\x1b[?u", kitty_keyboard_request);
    try t.expectEqualStrings("\x1b[?2026$p", comptime decrqm(2026));
}

test "DA1" {
    const t = std.testing;
    var s = reply.Scanner.init("\x1b[?62;4;22c");
    const d = parseDa1(s.next().?.csi).?;
    try t.expect(d.has(da1_sixel));
    try t.expect(d.has(62));
    try t.expect(!d.has(9));
    var s2 = reply.Scanner.init("\x1b[?1;2c");
    try t.expect(!parseDa1(s2.next().?.csi).?.has(da1_sixel));
}

test "DECRPM" {
    const t = std.testing;
    var s = reply.Scanner.init("\x1b[?2026;2$y\x1b[?1004;0$y\x1b[?9;9$y");
    const a = parseDecrpm(s.next().?.csi).?;
    try t.expectEqual(@as(u32, 2026), a.mode);
    try t.expectEqual(ModeState.reset, a.state);
    try t.expect(a.state.recognized());
    try t.expect(!parseDecrpm(s.next().?.csi).?.state.recognized());
    try t.expect(parseDecrpm(s.next().?.csi) == null); // Pm out of range
}

test "kitty keyboard and XTVERSION" {
    const t = std.testing;
    var s = reply.Scanner.init("\x1b[?0u\x1bP>|kitty(0.40.1)\x1b\\");
    try t.expectEqual(@as(u32, 0), parseKittyKeyboard(s.next().?.csi).?);
    try t.expectEqualStrings("kitty(0.40.1)", parseXtversion(s.next().?.dcs).?);
    try t.expect(parseXtversion("something else") == null);
}

test "replies are not confused with each other" {
    var s = reply.Scanner.init("\x1b[?62;4c");
    const c = s.next().?.csi;
    try std.testing.expect(parseDecrpm(c) == null);
    try std.testing.expect(parseKittyKeyboard(c) == null);
}

test "cursor position reports" {
    const t = std.testing;
    var s = reply.Scanner.init("\x1b[12;40R\x1b[?1;2c\x1b[0;5R");
    const first = s.next().?.csi;
    try t.expectEqual(Cursor{ .row = 12, .col = 40 }, parseCursorPosition(first).?);
    try t.expect(parseCursorPosition(s.next().?.csi) == null); // DA1
    try t.expect(parseCursorPosition(s.next().?.csi) == null); // zero row
}
