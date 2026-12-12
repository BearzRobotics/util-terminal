// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Checks of how the screen behaves that need no person: each does something
//! to the cursor or the text and asks where the cursor is now (`CSI 6n`). The
//! idea comes from the ncurses test programs (lrtest, ins_wide, savescreen).
//!
//! The checks run on the alternate screen, which is cleared first and left
//! again afterwards, so nothing stays in the user's scrollback. Every request
//! is followed by a DA1 query, whose reply ends the wait. Inside a multiplexer
//! the multiplexer answers, so the results describe it.

const std = @import("std");
const queries = @import("../../protocol/csi/queries.zig");
const esc = @import("kitty").escape;
const reply = @import("kitty").reply;
const probe = @import("../detection/probe.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;
const Result = @import("result.zig").Result;

pub const Options = struct { idle_timeout_ms: i32 = 500 };

const Pos = queries.Cursor;

/// Send `setup`, ask for the cursor position, and return it; null if the
/// terminal did not answer.
fn where(session: *Session, o: Options, buf: []u8, setup: []const u8) SessionError!?Pos {
    try session.write(setup);
    try session.write(queries.cursor_position_request);
    try session.write(queries.da1_request);
    var len: usize = 0;
    while (len < buf.len) {
        if (probe.complete(buf[0..len])) break;
        const n = try session.read(buf[len..], o.idle_timeout_ms);
        if (n == 0) return null;
        len += n;
    }
    var s = reply.Scanner.init(buf[0..len]);
    while (s.next()) |item| switch (item) {
        .csi => |c| if (queries.parseCursorPosition(c)) |p| return p,
        else => {},
    };
    return null;
}

/// A check passes when the cursor is where `row;col` says.
fn expectAt(session: *Session, o: Options, buf: []u8, setup: []const u8, row: u32, col: u32, scratch: []u8) SessionError!Result {
    const got = (try where(session, o, buf, setup)) orelse return .{ .outcome = .no_reply, .message = "no cursor position report" };
    if (got.row == row and got.col == col) return .{ .outcome = .pass };
    const msg = std.fmt.bufPrint(scratch, "cursor at row {d} column {d}, expected row {d} column {d}", .{ got.row, got.col, row, col }) catch "wrong cursor position";
    return .{ .outcome = .fail, .message = msg };
}

pub const Check = struct {
    name: []const u8,
    setup: []const u8,
    row: u32,
    col: u32,
};

const csi = esc.CSI;

/// Tidy-up sent after every check: full scroll region, autowrap on, origin off.
const reset = csi ++ "r" ++ csi ++ "?7h" ++ csi ++ "?6l";

/// Checks that do not depend on the window size.
pub const checks = [_]Check{
    .{ .name = "screen: cursor position report (CUP, CPR)", .setup = reset ++ csi ++ "5;10H", .row = 5, .col = 10 },
    .{ .name = "screen: relative moves (CUU, CUD, CUF, CUB)", .setup = reset ++ csi ++ "10;10H" ++ csi ++ "3A" ++ csi ++ "4C" ++ csi ++ "2B" ++ csi ++ "1D", .row = 9, .col = 13 },
    .{ .name = "screen: column and row addressing (CHA, VPA)", .setup = reset ++ csi ++ "1;1H" ++ csi ++ "20G" ++ csi ++ "8d", .row = 8, .col = 20 },
    .{ .name = "screen: save and restore cursor (DECSC, DECRC)", .setup = reset ++ csi ++ "4;4H" ++ "\x1b7" ++ csi ++ "9;9H" ++ "\x1b8", .row = 4, .col = 4 },
    .{ .name = "screen: tab stops every 8 columns (HT)", .setup = reset ++ csi ++ "1;1H" ++ "\t\t", .row = 1, .col = 17 },
    .{ .name = "screen: repeat character (REP)", .setup = reset ++ csi ++ "3;1H" ++ "x" ++ csi ++ "4b", .row = 3, .col = 6 },
    .{ .name = "screen: line feed inside a scroll region scrolls it (DECSTBM)", .setup = reset ++ csi ++ "5;8r" ++ csi ++ "8;1H" ++ "\n", .row = 8, .col = 1 },
    .{ .name = "screen: line feed below a scroll region moves down", .setup = reset ++ csi ++ "5;8r" ++ csi ++ "9;1H" ++ "\n", .row = 10, .col = 1 },
    .{ .name = "screen: reverse index at the top of a scroll region stays there (RI)", .setup = reset ++ csi ++ "5;8r" ++ csi ++ "5;1H" ++ "\x1bM", .row = 5, .col = 1 },
};

/// Enter the alternate screen, cleared, cursor home.
pub fn enter(session: *Session) SessionError!void {
    try session.write(csi ++ "?1049h" ++ csi ++ "2J" ++ csi ++ "H");
}

/// Leave the alternate screen, with the modes the checks touch put back.
pub fn leave(session: *Session) SessionError!void {
    try session.write(reset ++ csi ++ "?1049l");
}

pub fn run(session: *Session, o: Options, buf: []u8, scratch: []u8, c: Check) SessionError!Result {
    return expectAt(session, o, buf, c.setup, c.row, c.col, scratch);
}

/// The cursor must come back where it was after a visit to the alternate
/// screen. Run on the main screen, before `enter`.
pub fn alternateScreenKeepsCursor(session: *Session, o: Options, buf: []u8, scratch: []u8) SessionError!Result {
    // The cursor is where it was found when the check ends, not at the place
    // the check moved it to.
    const was = try where(session, o, buf, "");
    defer if (was) |p| {
        var put: [32]u8 = undefined;
        if (std.fmt.bufPrint(&put, csi ++ "{d};{d}H", .{ p.row, p.col })) |seq| session.write(seq) catch {} else |_| {}
    };
    return expectAt(session, o, buf, csi ++ "7;12H" ++ csi ++ "?1049h" ++ csi ++ "3;3H" ++ csi ++ "?1049l", 7, 12, scratch);
}

/// Autowrap: a character written in the last column does not move to the next
/// line until another follows.
///
/// While the wrap is pending, terminals report the cursor in different places
/// (Kitty says column 1 of the next line), so the report is not taken then.
/// A carriage return shows which line the cursor is really on.
pub fn autowrap(session: *Session, o: Options, buf: []u8, scratch: []u8) SessionError!Result {
    const width = (try where(session, o, buf, reset ++ csi ++ "5;9999H")) orelse return .{ .outcome = .no_reply, .message = "no cursor position report" };
    var setup: [64]u8 = undefined;
    const held = std.fmt.bufPrint(&setup, "{s}{s}5;{d}Hx\rz", .{ reset, csi, width.col }) catch unreachable;
    const first = try expectAt(session, o, buf, held, 5, 2, scratch);
    if (first.outcome != .pass) return first;
    const wraps = std.fmt.bufPrint(&setup, "{s}{s}5;{d}Hxy", .{ reset, csi, width.col }) catch unreachable;
    return expectAt(session, o, buf, wraps, 6, 2, scratch);
}

/// With autowrap off, characters written past the last column do not wrap.
pub fn noAutowrap(session: *Session, o: Options, buf: []u8, scratch: []u8) SessionError!Result {
    const width = (try where(session, o, buf, reset ++ csi ++ "5;9999H")) orelse return .{ .outcome = .no_reply, .message = "no cursor position report" };
    var setup: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&setup, "{s}{s}?7l{s}5;{d}Hxyz\rq", .{ reset, csi, csi, width.col }) catch unreachable;
    return expectAt(session, o, buf, text, 5, 2, scratch);
}

/// Text whose width in cells is checked: write it at the start of a line and
/// see how far the cursor moved.
pub const Width = struct { name: []const u8, text: []const u8, cells: u32 };

pub const widths = [_]Width{
    .{ .name = "charset: ASCII letter takes 1 cell", .text = "a", .cells = 1 },
    .{ .name = "charset: accented letter U+00E9 takes 1 cell", .text = "\u{e9}", .cells = 1 },
    .{ .name = "charset: letter plus combining accent takes 1 cell", .text = "e\u{301}", .cells = 1 },
    .{ .name = "charset: box drawing U+2500 takes 1 cell", .text = "\u{2500}", .cells = 1 },
    .{ .name = "charset: ambiguous-width degree sign U+00B0 takes 1 cell", .text = "\u{b0}", .cells = 1 },
    .{ .name = "charset: half-width katakana U+FF71 takes 1 cell", .text = "\u{ff71}", .cells = 1 },
    .{ .name = "charset: CJK ideograph U+6F22 takes 2 cells", .text = "\u{6f22}", .cells = 2 },
    .{ .name = "charset: emoji U+1F600 takes 2 cells", .text = "\u{1f600}", .cells = 2 },
    .{ .name = "charset: zero width space U+200B takes 0 cells", .text = "\u{200b}", .cells = 0 },
    .{ .name = "charset: emoji family with joiners takes 2 cells (needs grapheme clustering)", .text = "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", .cells = 2 },
};

pub fn runWidth(session: *Session, o: Options, buf: []u8, scratch: []u8, w: Width) SessionError!Result {
    var setup: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&setup, "{s}{s}3;1H{s}", .{ reset, csi, w.text }) catch unreachable;
    return expectAt(session, o, buf, s, 3, 1 + w.cells, scratch);
}

test "check tables are consistent" {
    for (checks) |c| {
        try std.testing.expect(c.row >= 1 and c.col >= 1);
        try std.testing.expect(std.mem.startsWith(u8, c.setup, reset));
    }
    for (widths) |w| try std.testing.expect(w.text.len > 0);
}
