// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Colours and text styles: whether the terminal registers an attribute (asked
//! with DECRQSS), and sample sheets for what only a person can judge.

const std = @import("std");
const Io = std.Io;
const visual = @import("visual.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;

pub const Result = visual.Result;

pub const Attribute = struct {
    name: []const u8,
    /// SGR parameters to set.
    set: []const u8,
    /// What the report must then hold, with ':' and ';' counted as the same
    /// and empty parameters dropped.
    want: []const u8,
};

pub const colour_attributes = [_]Attribute{
    .{ .name = "colour: one of the 8 (SGR 31)", .set = "31", .want = "31" },
    .{ .name = "colour: bright (SGR 91)", .set = "91", .want = "91" },
    .{ .name = "colour: one of 256 (SGR 38;5)", .set = "38;5;123", .want = "38;5;123" },
    .{ .name = "colour: 24-bit (SGR 38;2)", .set = "38;2;1;2;3", .want = "38;2;1;2;3" },
};

/// Underline shapes are not asked about: a terminal may draw one and still
/// report only "underlined".
pub const text_attributes = [_]Attribute{
    .{ .name = "style: bold", .set = "1", .want = "1" },
    .{ .name = "style: dim", .set = "2", .want = "2" },
    .{ .name = "style: italic", .set = "3", .want = "3" },
    .{ .name = "style: underline", .set = "4", .want = "4" },
    .{ .name = "style: blink", .set = "5", .want = "5" },
    .{ .name = "style: reverse", .set = "7", .want = "7" },
    .{ .name = "style: invisible", .set = "8", .want = "8" },
    .{ .name = "style: strikethrough", .set = "9", .want = "9" },
};

/// Set the attribute, ask what is in force, and reset.
pub fn registers(session: *Session, timeout_ms: i32, a: Attribute) SessionError!Result {
    var out: [96]u8 = undefined;
    // The device attributes request ends the wait on a terminal that does not
    // answer the question.
    const ask = std.fmt.bufPrint(&out, "\x1b[0;{s}m\x1bP$qm\x1b\\\x1b[0m\x1b[c", .{a.set}) catch unreachable;
    try session.write(ask);
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = try session.read(buf[len..], timeout_ms);
        if (n == 0) break;
        len += n;
        if (deviceReplyEnds(buf[0..len])) break;
    }
    return judge(buf[0..len], a.want);
}

fn deviceReplyEnds(bytes: []const u8) bool {
    const at = std.mem.indexOf(u8, bytes, "\x1b[?") orelse return false;
    return std.mem.indexOfScalarPos(u8, bytes, at, 'c') != null;
}

fn judge(bytes: []const u8, want: []const u8) Result {
    const unknown: Result = .{ .outcome = .skipped, .message = "the terminal does not report text attributes" };
    const start = std.mem.indexOf(u8, bytes, "\x1bP1$r") orelse
        return if (bytes.len == 0) .{ .outcome = .no_reply } else unknown;
    const body = bytes[start + 5 ..];
    const end = std.mem.indexOf(u8, body, "m\x1b\\") orelse return unknown;
    var have_buf: [256]u8 = undefined;
    var want_buf: [64]u8 = undefined;
    const have = normal(&have_buf, body[0..end]);
    return if (std.mem.indexOf(u8, have, normal(&want_buf, want)) != null)
        .{ .outcome = .pass }
    else
        .{ .outcome = .fail, .message = "not in the terminal's report of what is set" };
}

/// ";a;b;c;": one separator, no empty parameters.
fn normal(buf: []u8, params: []const u8) []const u8 {
    var len: usize = 0;
    buf[len] = ';';
    len += 1;
    var it = std.mem.tokenizeAny(u8, params, ";:");
    while (it.next()) |p| {
        if (len + p.len + 1 > buf.len) break;
        @memcpy(buf[len..][0..p.len], p);
        len += p.len;
        buf[len] = ';';
        len += 1;
    }
    return buf[0..len];
}

/// The colour sheets: 16 colours, the 256-colour table, a 24-bit ramp.
pub fn writeColourSheet(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("\r\n16 colours:\r\n");
    for ([_]u32{ 40, 100 }) |base| {
        for (0..8) |i| {
            const number = i + (if (base == 100) @as(usize, 8) else 0);
            // Dark figures on the light grey and white.
            const ink: u32 = if (i == 7) 30 else 97;
            try w.print("\x1b[{d};{d}m  {d: >2}  ", .{ base + i, ink, number });
        }
        try w.writeAll("\x1b[0m\r\n");
    }
    try w.writeAll("256 colours (the cube, then greys):\r\n");
    for (0..6) |row| {
        for (0..36) |i| try w.print("\x1b[48;5;{d}m  ", .{16 + row * 36 + i});
        try w.writeAll("\x1b[0m\r\n");
    }
    for (232..256) |i| try w.print("\x1b[48;5;{d}m   ", .{i});
    try w.writeAll("\x1b[0m\r\n24-bit:\r\n");
    for ([_][3]u32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 1, 1 } }) |on| {
        for (0..72) |i| {
            const v = i * 255 / 71;
            try w.print("\x1b[48;2;{d};{d};{d}m ", .{ v * on[0], v * on[1], v * on[2] });
        }
        try w.writeAll("\x1b[0m\r\n");
    }
}

pub fn writeTextSheet(w: *Io.Writer) Io.Writer.Error!void {
    const styles = [_][2][]const u8{
        .{ "1", "bold" },                                .{ "2", "dim" },
        .{ "3", "italic" },                              .{ "4", "underline" },
        .{ "4:2", "double underline" },                  .{ "4:3", "curly underline" },
        .{ "4:4", "dotted underline" },                  .{ "4:5", "dashed underline" },
        .{ "4m\x1b[58:2::255:0:0", "underline in red" }, .{ "53", "overline" },
        .{ "9", "strikethrough" },                       .{ "7", "reverse" },
        .{ "5", "blinking" },                            .{ "8", "invisible" },
    };
    try w.writeAll("\r\n");
    for (styles) |s| try w.print("  {s: <18} \x1b[{s}mThe quick brown fox\x1b[0m\r\n", .{ s[1], s[0] });
}

fn show(session: *Session, sheet: *const fn (*Io.Writer) Io.Writer.Error!void) SessionError!void {
    var buf: [8192]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    sheet(&w) catch return error.WriteFailed;
    try session.write(w.buffered());
}

pub fn colourSheet(session: *Session) SessionError!Result {
    try show(session, &writeColourSheet);
    const a = try visual.ask(session, "Are the 16 and 256 colours all distinct, and the 24-bit bars smooth?");
    return visual.verdict(a, "the colours are not drawn as expected");
}

pub fn textSheet(session: *Session) SessionError!Result {
    try show(session, &writeTextSheet);
    const a = try visual.ask(session, "Does each sample look like its name (the last one hidden)?");
    return visual.verdict(a, "some styles are not drawn as named");
}

test "judging the report" {
    const t = std.testing;
    const da = "\x1b[?62;c";
    try t.expectEqual(.pass, judge("\x1bP1$r0;38:2:1:2:3m\x1b\\" ++ da, "38;2;1;2;3").outcome);
    try t.expectEqual(.pass, judge("\x1bP1$r0;38:2::1:2:3m\x1b\\" ++ da, "38;2;1;2;3").outcome);
    try t.expectEqual(.fail, judge("\x1bP1$r0;38:5:16m\x1b\\" ++ da, "38;2;1;2;3").outcome);
    try t.expectEqual(.fail, judge("\x1bP1$r0;31m\x1b\\" ++ da, "1").outcome);
    try t.expectEqual(.skipped, judge("\x1bP0$r\x1b\\" ++ da, "1").outcome);
    try t.expectEqual(.skipped, judge(da, "1").outcome);
    try t.expectEqual(.no_reply, judge("", "1").outcome);
    try t.expect(deviceReplyEnds(da));
    try t.expect(!deviceReplyEnds("\x1bP1$r0m\x1b\\"));
}

test "sheets fit their buffer" {
    var buf: [8192]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeColourSheet(&w);
    w = .fixed(&buf);
    try writeTextSheet(&w);
}
