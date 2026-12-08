// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Incremental scanner for the replies a terminal sends to queries.
//!
//! It splits a byte buffer into control sequences without interpreting them;
//! protocol modules decide what a given CSI/DCS/APC means. Slices point into
//! the scanned buffer. Anything that is not part of a recognised sequence is
//! reported as `.other`, one byte at a time, so garbage never stalls the scan.
//!
//! Sequence shapes follow ECMA-48 §5.4: CSI = ESC [ P...P I...I F with
//! parameter bytes 0x30-0x3F, intermediates 0x20-0x2F and final 0x40-0x7E;
//! string sequences (DCS, OSC, APC) end at ST (ESC \) or, for OSC, BEL.

const std = @import("std");

pub const Csi = struct {
    /// Parameter bytes, including a leading private marker (`?`, `>`, `<`, `=`).
    params: []const u8,
    intermediates: []const u8,
    final: u8,
};

pub const Reply = union(enum) {
    csi: Csi,
    /// Body between `ESC P` and ST.
    dcs: []const u8,
    /// Body between `ESC ]` and ST/BEL.
    osc: []const u8,
    /// Body between `ESC _` and ST.
    apc: []const u8,
    /// A byte outside any recognised sequence.
    other: u8,
    /// The buffer ends inside a sequence; more input may complete it.
    incomplete,
};

pub const Scanner = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Scanner {
        return .{ .buf = buf };
    }

    /// The next item, or null at the end of the buffer.
    pub fn next(s: *Scanner) ?Reply {
        if (s.pos >= s.buf.len) return null;
        const b = s.buf[s.pos];
        if (b != 0x1b) {
            s.pos += 1;
            return .{ .other = b };
        }
        if (s.pos + 1 >= s.buf.len) return s.stop();
        switch (s.buf[s.pos + 1]) {
            '[' => return s.csi(),
            'P' => return s.string('P'),
            ']' => return s.string(']'),
            '_' => return s.string('_'),
            else => {
                s.pos += 1;
                return .{ .other = b };
            },
        }
    }

    fn stop(s: *Scanner) Reply {
        s.pos = s.buf.len;
        return .incomplete;
    }

    fn csi(s: *Scanner) Reply {
        const start = s.pos + 2;
        var i = start;
        while (i < s.buf.len and s.buf[i] >= 0x30 and s.buf[i] <= 0x3f) i += 1;
        const params_end = i;
        while (i < s.buf.len and s.buf[i] >= 0x20 and s.buf[i] <= 0x2f) i += 1;
        const inter_end = i;
        if (i >= s.buf.len) return s.stop();
        const f = s.buf[i];
        if (f < 0x40 or f > 0x7e) {
            // Malformed: drop the ESC and let the rest be rescanned as bytes.
            s.pos += 1;
            return .{ .other = 0x1b };
        }
        s.pos = i + 1;
        return .{ .csi = .{
            .params = s.buf[start..params_end],
            .intermediates = s.buf[params_end..inter_end],
            .final = f,
        } };
    }

    fn string(s: *Scanner, kind: u8) Reply {
        const start = s.pos + 2;
        var i = start;
        while (i < s.buf.len) : (i += 1) {
            const c = s.buf[i];
            if (c == 0x1b) {
                if (i + 1 >= s.buf.len) return s.stop();
                if (s.buf[i + 1] == '\\') return s.finish(kind, start, i, i + 2);
            } else if (c == 0x07 and kind == ']') {
                return s.finish(kind, start, i, i + 1);
            }
        }
        return s.stop();
    }

    fn finish(s: *Scanner, kind: u8, start: usize, end: usize, next_pos: usize) Reply {
        s.pos = next_pos;
        const body = s.buf[start..end];
        return switch (kind) {
            'P' => .{ .dcs = body },
            ']' => .{ .osc = body },
            else => .{ .apc = body },
        };
    }
};

/// Parse the semicolon-separated decimal parameters in `text` (private marker
/// already removed) into `out`; returns the filled prefix. Empty fields parse
/// as 0, per ECMA-48 default handling. Extra parameters are ignored and
/// non-numeric fields yield null.
pub fn parseParams(text: []const u8, out: []u32) ?[]const u32 {
    if (text.len == 0) return out[0..0];
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, ';');
    while (it.next()) |field| {
        if (n == out.len) break;
        out[n] = if (field.len == 0) 0 else std.fmt.parseInt(u32, field, 10) catch return null;
        n += 1;
    }
    return out[0..n];
}

test "scans CSI, DCS, APC and stray bytes" {
    const t = std.testing;
    var s = Scanner.init("x\x1b[?62;4c\x1bP>|kitty(0.40)\x1b\\\x1b_Gi=31;OK\x1b\\");
    try t.expectEqual(@as(u8, 'x'), s.next().?.other);
    const c = s.next().?.csi;
    try t.expectEqualStrings("?62;4", c.params);
    try t.expectEqual(@as(u8, 'c'), c.final);
    try t.expectEqualStrings(">|kitty(0.40)", s.next().?.dcs);
    try t.expectEqualStrings("Gi=31;OK", s.next().?.apc);
    try t.expect(s.next() == null);
}

test "CSI with intermediates (DECRPM)" {
    var s = Scanner.init("\x1b[?2026;2$y");
    const c = s.next().?.csi;
    try std.testing.expectEqualStrings("?2026;2", c.params);
    try std.testing.expectEqualStrings("$", c.intermediates);
    try std.testing.expectEqual(@as(u8, 'y'), c.final);
}

test "truncated sequences are incomplete, not misparsed" {
    const t = std.testing;
    inline for (.{ "\x1b", "\x1b[?62;", "\x1bP>|abc", "\x1bP>|abc\x1b", "\x1b_Gi=1" }) |text| {
        var s = Scanner.init(text);
        try t.expect(s.next().? == .incomplete);
        try t.expect(s.next() == null);
    }
}

test "OSC ends at BEL or ST" {
    const t = std.testing;
    var s = Scanner.init("\x1b]11;rgb:0000/0000/0000\x07\x1b]10;rgb:ffff/ffff/ffff\x1b\\");
    try t.expectEqualStrings("11;rgb:0000/0000/0000", s.next().?.osc);
    try t.expectEqualStrings("10;rgb:ffff/ffff/ffff", s.next().?.osc);
}

test "malformed CSI does not stall" {
    var s = Scanner.init("\x1b[\x01ok");
    try std.testing.expectEqual(@as(u8, 0x1b), s.next().?.other);
}

test "parseParams" {
    const t = std.testing;
    var buf: [4]u32 = undefined;
    try t.expectEqualSlices(u32, &.{ 62, 4, 22 }, parseParams("62;4;22", &buf).?);
    try t.expectEqualSlices(u32, &.{ 0, 5 }, parseParams(";5", &buf).?);
    try t.expect(parseParams("6x", &buf) == null);
    try t.expectEqual(@as(usize, 0), parseParams("", &buf).?.len);
}
