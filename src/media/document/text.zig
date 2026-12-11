// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Printing text that came out of a document. It is untrusted: a title or a
//! page can hold escape sequences meant for the reader's terminal.

const std = @import("std");
const Io = std.Io;
const safe_text = @import("../../safe_text.zig");

/// Write `s` as UTF-8, with `?` in place of control characters (C0, DEL and
/// C1) and of bytes that are not UTF-8. Tabs become spaces. The rules are in
/// `safe_text`, which every part of the project shares.
pub fn writeSafe(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    return safe_text.writeSafe(w, s);
}

test "writeSafe keeps text and neutralises control characters and bad bytes" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeSafe(&w, "é\x1b[2J\t\u{9b}x\xff\xc3");
    try t.expectEqualStrings("é?[2J ?x??", w.buffered());
}
