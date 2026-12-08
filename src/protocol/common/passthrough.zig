// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Multiplexer passthrough: sending a control sequence through tmux to the
//! terminal outside it.
//!
//! tmux does not forward sequences it does not understand. It can be told to
//! forward one by wrapping it in a DCS whose content starts with `tmux;`, with
//! every ESC in the wrapped sequence doubled:
//!
//!     ESC P tmux ; <sequence with each ESC written as ESC ESC> ESC \
//!
//! Source: tmux FAQ, "What is the passthrough escape sequence and how do I use
//! it?" (https://github.com/tmux/tmux/wiki/FAQ, read 2026-12-05); the option
//! that permits it is `allow-passthrough` (tmux(1), default off; `on` allows it
//! in visible panes, `all` in every pane).
//!
//! The outside terminal's reply to a wrapped query comes back to the program
//! as ordinary input (tested with tmux 3.6 inside Kitty 0.45.0, see
//! docs/protocols/detection.md). GNU screen has a similar DCS passthrough, but
//! it is not implemented here.

const std = @import("std");
const Io = std.Io;

pub const Mode = enum {
    /// Write sequences as they are.
    none,
    /// Wrap each sequence for tmux.
    tmux,
};

/// Write one complete control sequence, wrapped for `mode`.
pub fn write(w: *Io.Writer, mode: Mode, seq: []const u8) Io.Writer.Error!void {
    switch (mode) {
        .none => try w.writeAll(seq),
        .tmux => {
            try w.writeAll("\x1bPtmux;");
            var start: usize = 0;
            for (seq, 0..) |b, i| {
                if (b != 0x1b) continue;
                try w.writeAll(seq[start .. i + 1]);
                try w.writeByte(0x1b); // the doubled ESC
                start = i + 1;
            }
            try w.writeAll(seq[start..]);
            try w.writeAll("\x1b\\");
        },
    }
}

/// Size of `seq` once wrapped for tmux: for sizing buffers.
pub fn wrappedLen(seq: []const u8) usize {
    return "\x1bPtmux;".len + seq.len + std.mem.count(u8, seq, "\x1b") + "\x1b\\".len;
}

test "none leaves the sequence alone" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try write(&aw.writer, .none, "\x1b_Ga=q\x1b\\");
    try std.testing.expectEqualStrings("\x1b_Ga=q\x1b\\", aw.written());
}

test "tmux wrapping doubles every ESC (the FAQ's own example)" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try write(&aw.writer, .tmux, "\x1b]1337;SetProfile=NewProfileName\x07");
    try std.testing.expectEqualStrings("\x1bPtmux;\x1b\x1b]1337;SetProfile=NewProfileName\x07\x1b\\", aw.written());
}

test "a graphics command has two ESCs, both doubled" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const seq = "\x1b_Gi=31;OK\x1b\\";
    try write(&aw.writer, .tmux, seq);
    try std.testing.expectEqualStrings("\x1bPtmux;\x1b\x1b_Gi=31;OK\x1b\x1b\\\x1b\\", aw.written());
    try std.testing.expectEqual(aw.written().len, wrappedLen(seq));
}

test "empty and ESC-only sequences" {
    var aw: Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try write(&aw.writer, .tmux, "");
    try write(&aw.writer, .tmux, "\x1b");
    try std.testing.expectEqualStrings("\x1bPtmux;\x1b\\\x1bPtmux;\x1b\x1b\x1b\\", aw.written());
}
