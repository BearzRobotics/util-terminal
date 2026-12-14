// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Keys and mouse reports as a full-screen program receives them: legacy key
//! sequences and SGR mouse reports (xterm "Control Sequences", mode 1006).

const std = @import("std");

pub const Key = union(enum) {
    /// A character, already decoded from UTF-8.
    char: u21,
    /// Alt (Meta) and a character: ESC followed by it.
    alt: u21,
    /// Control and a letter, as the lower-case letter.
    ctrl: u8,
    enter,
    escape,
    backspace,
    tab,
    up,
    down,
    left,
    right,
    page_up,
    page_down,
    home,
    end,
    delete,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    mouse: Mouse,
    /// Something not used here.
    other,
};

pub const Mouse = struct {
    /// Cell, counted from 0.
    x: u16,
    y: u16,
    kind: enum { press, release, wheel_up, wheel_down, other },
};

pub const Parsed = struct { key: Key, len: usize };

/// The first key of `bytes`, and how many bytes it took; null when empty. A
/// lone ESC at the end of a read is the Escape key.
pub fn next(bytes: []const u8) ?Parsed {
    if (bytes.len == 0) return null;
    const b = bytes[0];
    if (b == 0x1b) return escape(bytes);
    const key: Key = switch (b) {
        '\r', '\n' => .enter,
        '\t' => .tab,
        0x7f, 0x08 => .backspace,
        1...7, 11, 12, 14...26 => .{ .ctrl = 'a' + b - 1 },
        0, 27...31 => .other,
        else => {
            const n = std.unicode.utf8ByteSequenceLength(b) catch return .{ .key = .other, .len = 1 };
            if (n > bytes.len) return .{ .key = .other, .len = bytes.len };
            const cp = std.unicode.utf8Decode(bytes[0..n]) catch return .{ .key = .other, .len = 1 };
            return .{ .key = .{ .char = cp }, .len = n };
        },
    };
    return .{ .key = key, .len = 1 };
}

fn escape(bytes: []const u8) Parsed {
    if (bytes.len == 1) return .{ .key = .escape, .len = 1 };
    if (bytes[1] == 'O' and bytes.len >= 3) {
        const key: Key = switch (bytes[2]) {
            'P' => .f1,
            'Q' => .f2,
            'R' => .f3,
            'S' => .f4,
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            else => .other,
        };
        return .{ .key = key, .len = 3 };
    }
    if (bytes[1] != '[') {
        if (bytes[1] == 0x1b) return .{ .key = .escape, .len = 1 };
        const inner = next(bytes[1..]).?;
        return .{ .key = if (inner.key == .char) .{ .alt = inner.key.char } else .other, .len = 1 + inner.len };
    }
    // CSI: parameters, then a final byte in 0x40-0x7e.
    var i: usize = 2;
    while (i < bytes.len and (bytes[i] < 0x40 or bytes[i] > 0x7e)) i += 1;
    if (i == bytes.len) return .{ .key = .other, .len = bytes.len };
    const params = bytes[2..i];
    const final = bytes[i];
    const len = i + 1;
    if (params.len > 0 and params[0] == '<') return .{ .key = mouse(params[1..], final), .len = len };
    const key: Key = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .f1,
        'Q' => .f2,
        'R' => .f3,
        'S' => .f4,
        '~' => blk: {
            var it = std.mem.splitScalar(u8, params, ';');
            const n = std.fmt.parseInt(u16, it.first(), 10) catch break :blk .other;
            break :blk switch (n) {
                1, 7 => .home,
                4, 8 => .end,
                3 => .delete,
                5 => .page_up,
                6 => .page_down,
                11 => .f1,
                12 => .f2,
                13 => .f3,
                14 => .f4,
                15 => .f5,
                17 => .f6,
                18 => .f7,
                19 => .f8,
                20 => .f9,
                21 => .f10,
                else => .other,
            };
        },
        else => .other,
    };
    return .{ .key = key, .len = len };
}

/// `b;x;y` followed by M (press) or m (release).
fn mouse(params: []const u8, final: u8) Key {
    var it = std.mem.splitScalar(u8, params, ';');
    const b = std.fmt.parseInt(u16, it.next() orelse return .other, 10) catch return .other;
    const x = std.fmt.parseInt(u16, it.next() orelse return .other, 10) catch return .other;
    const y = std.fmt.parseInt(u16, it.next() orelse return .other, 10) catch return .other;
    if (x == 0 or y == 0 or (final != 'M' and final != 'm')) return .other;
    return .{
        .mouse = .{
            .x = x - 1,
            .y = y - 1,
            // 64 and 65 are up and down; 66 and 67 are the sideways wheel.
            .kind = if (b & 64 != 0)
                (if (b & 2 != 0) .other else if (b & 1 == 0) .wheel_up else .wheel_down)
            else if (b & 32 != 0 or b & 3 != 0)
                .other
            else if (final == 'M') .press else .release,
        },
    };
}

/// How many bytes at the end of `bytes` begin something whose rest has not
/// arrived: an escape sequence, a lone Escape or part of a UTF-8 character.
pub fn unfinished(bytes: []const u8) usize {
    if (std.mem.lastIndexOfScalar(u8, bytes, 0x1b)) |at| {
        const tail = bytes[at..];
        if (tail.len == 1) return 1;
        if (tail.len == 2 and tail[1] == 'O') return 2;
        if (tail[1] == '[') {
            for (tail[2..]) |c| {
                if (c < 0x20 or c > 0x3f) return 0;
            }
            return tail.len;
        }
    }
    var back: usize = 1;
    while (back <= @min(bytes.len, 3)) : (back += 1) {
        const c = bytes[bytes.len - back];
        if (c & 0xc0 == 0x80) continue;
        const n = std.unicode.utf8ByteSequenceLength(c) catch return 0;
        return if (n > back) back else 0;
    }
    return 0;
}

test "what is left unfinished at the end of a read" {
    const t = std.testing;
    for ([_][]const u8{ "", "a", "\x1b[A", "\x1b[<65;1;1M", "\x1bOP", "é", "\x1bf" }) |whole| try t.expectEqual(0, unfinished(whole));
    try t.expectEqual(1, unfinished("a\x1b"));
    try t.expectEqual(2, unfinished("\x1bO"));
    try t.expectEqual(2, unfinished("x\x1b["));
    try t.expectEqual(6, unfinished("\x1b[<66;"));
    try t.expectEqual(1, unfinished("a\xc3"));
    try t.expectEqual(2, unfinished("\xe2\x86"));
}

test "the sideways wheel does not scroll" {
    try expectKeys("\x1b[<66;5;5M\x1b[<67;5;5M", &.{
        .{ .mouse = .{ .x = 4, .y = 4, .kind = .other } },
        .{ .mouse = .{ .x = 4, .y = 4, .kind = .other } },
    });
}

fn expectKeys(bytes: []const u8, want: []const Key) !void {
    var rest = bytes;
    for (want) |w| {
        const p = next(rest) orelse return error.TooFewKeys;
        try std.testing.expectEqualDeep(w, p.key);
        rest = rest[p.len..];
    }
    try std.testing.expectEqual(@as(usize, 0), rest.len);
}

test "keys, alt, control and function keys" {
    try expectKeys("aé\r\x06\x1bf", &.{ .{ .char = 'a' }, .{ .char = 'é' }, .enter, .{ .ctrl = 'f' }, .{ .alt = 'f' } });
    try expectKeys("\x1b[A\x1b[6~\x1bOP\x1b[21~\x1b[1;5C", &.{ .up, .page_down, .f1, .f10, .right });
    try expectKeys("\x1bOQ\x1b[15~\x1b[19~", &.{ .f2, .f5, .f8 });
    try expectKeys("\x1b", &.{.escape});
}

test "SGR mouse reports" {
    try expectKeys("\x1b[<0;3;1M\x1b[<0;3;1m\x1b[<65;10;5M", &.{
        .{ .mouse = .{ .x = 2, .y = 0, .kind = .press } },
        .{ .mouse = .{ .x = 2, .y = 0, .kind = .release } },
        .{ .mouse = .{ .x = 9, .y = 4, .kind = .wheel_down } },
    });
    try expectKeys("\x1b[<0;0;1M", &.{.other});
    try expectKeys("\x1b[<x", &.{.other});
}
