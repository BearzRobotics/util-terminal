// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Checks that only a person can judge: a picture is drawn and the user says
//! whether it looks right. They need the stored check image (see
//! `kitty_graphics.transmit`), and leave it in place for the caller to delete.

const std = @import("std");
const Io = std.Io;
const kitty = @import("../../protocol/graphics/kitty.zig");
const kg = @import("kitty_graphics.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;

pub const Result = kg.Result;

/// How long to wait for the person to answer.
const answer_wait_ms = 120_000;

pub const Answer = enum { yes, no, skip, none };

/// Show `prompt` and read one key: y, n, or anything else to skip.
pub fn ask(session: *Session, prompt: []const u8) SessionError!Answer {
    try session.write(prompt);
    try session.write(" [y/n, any other key skips] ");
    var b: [64]u8 = undefined;
    var waited: i32 = 0;
    while (waited < answer_wait_ms) : (waited += 1000) {
        const n = try session.read(&b, 1000);
        for (b[0..n]) |c| switch (c) {
            'y', 'Y' => {
                try session.write("y\r\n");
                return .yes;
            },
            'n', 'N' => {
                try session.write("n\r\n");
                return .no;
            },
            // Terminal replies and escape sequences are not answers.
            0x1b, '[', ']', '?', ';', '$', 'c', 'R', '0'...'9' => {},
            else => {
                try session.write("\r\n");
                return .skip;
            },
        };
    }
    try session.write("\r\n");
    return .none;
}

pub fn verdict(a: Answer, what: []const u8) Result {
    return switch (a) {
        .yes => .{ .outcome = .pass },
        .no => .{ .outcome = .fail, .message = what },
        .skip => .{ .outcome = .skipped, .message = "skipped by the user" },
        .none => .{ .outcome = .no_reply, .message = "no answer" },
    };
}

/// Move the cursor below a picture `rows` tall that was drawn without moving it.
fn below(session: *Session, rows: u32) SessionError!void {
    var b: [64]u8 = undefined;
    var w = Io.Writer.fixed(&b);
    var i: u32 = 0;
    while (i < rows) : (i += 1) w.writeAll("\r\n") catch break;
    try session.write(w.buffered());
}

fn draw(session: *Session, o: kg.Options, buf: []u8, p: kitty.Placement) SessionError!?Result {
    const r = try kg.placeShown(session, o, buf, p);
    if (r.outcome != .pass) return r;
    try below(session, p.rows orelse 1);
    return null;
}

/// The check image is 2x2: red and green on top, blue and a half-transparent
/// white below.
pub fn colours(session: *Session, o: kg.Options, buf: []u8) SessionError!Result {
    try session.write("\r\nA picture of four blocks is drawn below.\r\n");
    if (try draw(session, o, buf, .{ .columns = 16, .rows = 6 })) |bad| return bad;
    const a = try ask(session, "Top row red then green, bottom row blue then a pale block: is that what you see?");
    return verdict(a, "the picture is not drawn as expected");
}

/// Only the top-left pixel (red) is shown.
pub fn cropped(session: *Session, o: kg.Options, buf: []u8) SessionError!Result {
    try session.write("\r\nA cropped picture is drawn below.\r\n");
    if (try draw(session, o, buf, .{ .columns = 8, .rows = 4, .crop = .{ .x = 0, .y = 0, .width = 1, .height = 1 } })) |bad| return bad;
    const a = try ask(session, "Is it one solid red block, with no green, blue or pale part?");
    return verdict(a, "the crop is not applied");
}

/// A picture is drawn, then deleted by id.
pub fn deleted(session: *Session, o: kg.Options, buf: []u8) SessionError!Result {
    try session.write("\r\nA picture is drawn below.\r\n");
    if (try draw(session, o, buf, .{ .columns = 8, .rows = 4 })) |bad| return bad;
    // The prompt comes after the drawing, so a key pressed in answer to it is
    // never read as part of the terminal's reply.
    try session.write("The picture will be deleted when you press a key.\r\n");
    var k: [16]u8 = undefined;
    var waited: i32 = 0;
    while (waited < answer_wait_ms) : (waited += 1000) {
        if (try session.read(&k, 1000) > 0) break;
    }
    var req: [128]u8 = undefined;
    var w = Io.Writer.fixed(&req);
    kitty.writeDeleteImage(&w, kg.check_id, true, o.mode) catch unreachable;
    try session.write(w.buffered());
    const a = try ask(session, "Did the picture above disappear?");
    return verdict(a, "the picture is still shown after it was deleted");
}
