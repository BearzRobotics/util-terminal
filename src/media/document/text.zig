// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Printing text that came out of a document. It is untrusted: a title or a
//! page can hold escape sequences meant for the reader's terminal.

const std = @import("std");
const Io = std.Io;

/// Write `s` as UTF-8, with `?` in place of control characters (C0, DEL and
/// C1) and of bytes that are not UTF-8. Tabs become spaces.
pub fn writeSafe(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n == 0 or i + n > s.len) {
            try w.writeByte('?');
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i..][0..n]) catch {
            try w.writeByte('?');
            i += 1;
            continue;
        };
        if (cp == '\t') {
            try w.writeByte(' ');
        } else if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) {
            try w.writeByte('?');
        } else try w.writeAll(s[i..][0..n]);
        i += n;
    }
}

test "writeSafe keeps text and neutralises control characters and bad bytes" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeSafe(&w, "é\x1b[2J\t\u{9b}x\xff\xc3");
    try t.expectEqualStrings("é?[2J ?x??", w.buffered());
}
