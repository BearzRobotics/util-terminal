// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Say in words what the terminal sent: Kitty and legacy key sequences, SGR
//! mouse reports, focus and paste markers.

const std = @import("std");
const safe_text = @import("../../safe_text.zig");
const Io = std.Io;

/// Switch on everything that is reported, and off again: all keys with their
/// releases, mouse buttons and drags, focus and bracketed paste.
pub const enable = "\x1b[>11u\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?1004h\x1b[?2004h";
pub const disable = "\x1b[?2004l\x1b[?1004l\x1b[?1006l\x1b[?1002l\x1b[?1000l\x1b[<u";

/// The length of the first event in `bytes` (at least 1 if there is any).
pub fn length(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    if (bytes[0] != 0x1b) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch 1;
        return @min(n, bytes.len);
    }
    if (bytes.len == 1) return 1;
    if (bytes[1] == '[') {
        var i: usize = 2;
        while (i < bytes.len) : (i += 1) if (bytes[i] >= 0x40 and bytes[i] <= 0x7e) return i + 1;
        return bytes.len;
    }
    if (bytes[1] == 'O') return @min(3, bytes.len);
    if (bytes[1] == 0x1b) return 1;
    return 1 + length(bytes[1..]);
}

/// True for Ctrl-C, or the press of an unmodified q: how a viewer is left.
pub fn quits(event: []const u8) bool {
    if (std.mem.eql(u8, event, "\x03") or std.mem.eql(u8, event, "q")) return true;
    const k = csiKey(event) orelse return false;
    if (k.final != 'u' or k.event != 1) return false;
    // Lock keys do not count as modifiers.
    const mods = (k.mods - 1) & 0x3f;
    return (k.code == 'c' and mods == 4) or (k.code == 'q' and mods == 0);
}

const CsiKey = struct { code: u32, mods: u32, event: u32, final: u8 };

/// `CSI code[:..] ; mods[:event] [; text] final` for u, ~ and the letter keys.
fn csiKey(e: []const u8) ?CsiKey {
    if (e.len < 3 or !std.mem.startsWith(u8, e, "\x1b[")) return null;
    const final = e[e.len - 1];
    if (std.mem.indexOfScalar(u8, "u~ABCDEFHPQRS", final) == null) return null;
    var fields = std.mem.splitScalar(u8, e[2 .. e.len - 1], ';');
    var first = std.mem.splitScalar(u8, fields.first(), ':');
    const code_text = first.first();
    const code = if (code_text.len == 0) 1 else std.fmt.parseInt(u32, code_text, 10) catch return null;
    var key: CsiKey = .{ .code = code, .mods = 1, .event = 1, .final = final };
    if (fields.next()) |second| {
        var parts = std.mem.splitScalar(u8, second, ':');
        key.mods = @max(1, std.fmt.parseInt(u32, parts.first(), 10) catch 1);
        if (parts.next()) |ev| key.event = std.fmt.parseInt(u32, ev, 10) catch 1;
    }
    return key;
}

/// Describe one event, as split by `length`.
pub fn describe(w: *Io.Writer, e: []const u8) Io.Writer.Error!void {
    if (e.len == 0) return;
    if (std.mem.eql(u8, e, "\x1b[I")) return w.writeAll("window gained focus");
    if (std.mem.eql(u8, e, "\x1b[O")) return w.writeAll("window lost focus");
    if (std.mem.eql(u8, e, "\x1b[200~")) return w.writeAll("paste begins");
    if (std.mem.eql(u8, e, "\x1b[201~")) return w.writeAll("paste ends");
    if (std.mem.startsWith(u8, e, "\x1b[<")) return describeMouse(w, e);
    if (csiKey(e)) |k| {
        try w.writeAll("key ");
        try writeMods(w, k.mods - 1);
        try writeKeyName(w, k);
        return w.writeAll(switch (k.event) {
            2 => ", repeated",
            3 => ", released",
            else => ", pressed",
        });
    }
    if (e[0] == 0x1b) {
        if (e.len == 1) return w.writeAll("key escape");
        if (e.len == 3 and e[1] == 'O') {
            const name: ?[]const u8 = switch (e[2]) {
                'P' => "F1",
                'Q' => "F2",
                'R' => "F3",
                'S' => "F4",
                'A' => "up",
                'B' => "down",
                'C' => "right",
                'D' => "left",
                'H' => "home",
                'F' => "end",
                else => null,
            };
            if (name) |n| return w.print("key {s}", .{n});
        }
        if (e[1] != '[') {
            try w.writeAll("with alt: ");
            return describe(w, e[1..]);
        }
        return w.writeAll("a sequence not known here");
    }
    if (e[0] == '\r') return w.writeAll("key enter");
    if (e[0] == '\t') return w.writeAll("key tab");
    if (e[0] == 0x7f) return w.writeAll("key backspace");
    if (e[0] == 0) return w.writeAll("key ctrl+space");
    if (e[0] < 0x1b) return w.print("key ctrl+{c}", .{'a' + e[0] - 1});
    if (e[0] < 0x20) return w.print("control byte {d}", .{e[0]});
    if (!std.unicode.utf8ValidateSlice(e)) return w.writeAll("bytes that are not UTF-8");
    try w.writeAll("text ");
    try safe_text.write(w, e, .mark);
}

fn writeMods(w: *Io.Writer, bits: u32) Io.Writer.Error!void {
    for ([_][]const u8{ "shift+", "alt+", "ctrl+", "super+", "hyper+", "meta+", "capslock+", "numlock+" }, 0..) |name, i| {
        if (bits & (@as(u32, 1) << @intCast(i)) != 0) try w.writeAll(name);
    }
}

fn writeKeyName(w: *Io.Writer, k: CsiKey) Io.Writer.Error!void {
    const name: ?[]const u8 = switch (k.final) {
        'A' => "up",
        'B' => "down",
        'C' => "right",
        'D' => "left",
        'E' => "keypad 5",
        'F' => "end",
        'H' => "home",
        'P' => "F1",
        'Q' => "F2",
        'R' => "F3",
        'S' => "F4",
        '~' => switch (k.code) {
            2 => "insert",
            3 => "delete",
            5 => "page up",
            6 => "page down",
            7 => "home",
            8 => "end",
            11 => "F1",
            12 => "F2",
            13 => "F3",
            14 => "F4",
            15 => "F5",
            17 => "F6",
            18 => "F7",
            19 => "F8",
            20 => "F9",
            21 => "F10",
            23 => "F11",
            24 => "F12",
            else => null,
        },
        else => switch (k.code) {
            9 => "tab",
            13 => "enter",
            27 => "escape",
            32 => "space",
            127 => "backspace",
            57358 => "caps lock",
            57359 => "scroll lock",
            57360 => "num lock",
            57361 => "print screen",
            57362 => "pause",
            57363 => "menu",
            57441 => "left shift",
            57442 => "left control",
            57443 => "left alt",
            57444 => "left super",
            57447 => "right shift",
            57448 => "right control",
            57449 => "right alt",
            57450 => "right super",
            else => null,
        },
    };
    if (name) |n| return w.writeAll(n);
    if (k.final == 'u' and try writeProtocolKey(w, k.code)) return;
    // Codes from 57344 are Kitty's own for keys with no character.
    if (k.final == 'u' and k.code > 0x20 and (k.code < 57344 or k.code > 63743)) {
        var utf8: [4]u8 = undefined;
        if (k.code <= 0x10ffff) if (std.unicode.utf8Encode(@intCast(k.code), &utf8)) |n| return w.writeAll(utf8[0..n]) else |_| {};
    }
    try w.print("number {d}", .{k.code});
}

/// The keys the Kitty keyboard protocol numbers from 57376 on that the table
/// above does not hold: F13 to F35, the keypad, media keys, hyper and meta.
fn writeProtocolKey(w: *Io.Writer, code: u32) Io.Writer.Error!bool {
    switch (code) {
        57376...57398 => try w.print("F{d}", .{code - 57376 + 13}),
        57399...57408 => try w.print("keypad {d}", .{code - 57399}),
        57409...57427 => try w.print("keypad {s}", .{([_][]const u8{
            "decimal", "divide", "multiply", "subtract", "add",     "enter",     "equal", "separator",
            "left",    "right",  "up",       "down",     "page up", "page down", "home",  "end",
            "insert",  "delete", "begin",
        })[code - 57409]}),
        57428...57440 => try w.writeAll(([_][]const u8{
            "media play",         "media pause",  "media play/pause", "media reverse",        "media stop",
            "media fast forward", "media rewind", "media next track", "media previous track", "media record",
            "volume down",        "volume up",    "mute",
        })[code - 57428]),
        57445 => try w.writeAll("left hyper"),
        57446 => try w.writeAll("left meta"),
        57451 => try w.writeAll("right hyper"),
        57452 => try w.writeAll("right meta"),
        57453 => try w.writeAll("iso level 3 shift"),
        57454 => try w.writeAll("iso level 5 shift"),
        else => return false,
    }
    return true;
}

fn describeMouse(w: *Io.Writer, e: []const u8) Io.Writer.Error!void {
    const bad = "a mouse report not understood";
    const final = e[e.len - 1];
    if (e.len < 4 or (final != 'M' and final != 'm')) return w.writeAll(bad);
    var it = std.mem.splitScalar(u8, e[3 .. e.len - 1], ';');
    var v: [3]u32 = undefined;
    for (&v) |*x| x.* = std.fmt.parseInt(u32, it.next() orelse return w.writeAll(bad), 10) catch return w.writeAll(bad);
    const b = v[0];
    try w.writeAll("mouse ");
    // Shift 4, alt 8, control 16.
    try writeMods(w, ((b >> 2) & 1) | (((b >> 3) & 1) << 1) | (((b >> 4) & 1) << 2));
    if (b & 64 != 0) {
        try w.print("wheel {s}", .{([_][]const u8{ "up", "down", "left", "right" })[b & 3]});
    } else {
        if (b & 128 != 0) {
            try w.print("button {d}", .{8 + (b & 3)});
        } else {
            try w.writeAll(([_][]const u8{ "left button", "middle button", "right button", "no button" })[b & 3]);
        }
        try w.writeAll(if (b & 32 != 0) " dragged" else if (final == 'M') " pressed" else " released");
    }
    try w.print(" at column {d}, row {d}", .{ v[1], v[2] });
}

/// The bytes of an event, made safe to print.
pub fn writeBytes(w: *Io.Writer, e: []const u8) Io.Writer.Error!void {
    for (e) |c| switch (c) {
        0x1b => try w.writeAll("ESC "),
        0x21...0x7e => try w.writeByte(c),
        else => try w.print("\\x{x:0>2}", .{c}),
    };
}

fn expectSays(event: []const u8, want: []const u8) !void {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(event.len, length(event));
    try describe(&w, event);
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "keys, mouse and markers in words" {
    try expectSays("\x1b[97;5u", "key ctrl+a, pressed");
    try expectSays("\x1b[97;1:3u", "key a, released");
    try expectSays("\x1b[57441;2:2u", "key shift+left shift, repeated");
    try expectSays("\x1b[1;3A", "key alt+up, pressed");
    try expectSays("\x1b[3~", "key delete, pressed");
    try expectSays("\x1b[57414u", "key keypad enter, pressed");
    try expectSays("\x1b[57376u", "key F13, pressed");
    try expectSays("\x1b[57435u", "key media next track, pressed");
    try expectSays("\x1b[57445u", "key left hyper, pressed");
    try expectSays("\x1bOP", "key F1");
    try expectSays("\x1bx", "with alt: text x");
    try expectSays("\x03", "key ctrl+c");
    try expectSays("é", "text é");
    try expectSays("\x1b[<0;3;4M", "mouse left button pressed at column 3, row 4");
    try expectSays("\x1b[<16;3;4m", "mouse ctrl+left button released at column 3, row 4");
    try expectSays("\x1b[<65;1;1M", "mouse wheel down at column 1, row 1");
    try expectSays("\x1b[<34;1;2M", "mouse right button dragged at column 1, row 2");
    try expectSays("\x1b[200~", "paste begins");
    try expectSays("\x1b[<1;2M", "a mouse report not understood");
}

test "splitting and leaving" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 5), length("\x1b[97uab"));
    try t.expectEqual(@as(usize, 2), length("é!"));
    try t.expect(quits("q") and quits("\x03") and quits("\x1b[113u") and quits("\x1b[99;5u") and quits("\x1b[113;129u"));
    try t.expect(!quits("\x1b[113;1:3u") and !quits("\x1b[113;5u") and !quits("a"));
    var buf: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeBytes(&w, "\x1b[A\r");
    try t.expectEqualStrings("ESC [A\\x0d", w.buffered());
}

test "typed or pasted text is shown without controls" {
    // One character per event, as `length` splits them.
    try expectSays("\u{9b}", "text ?");
    try expectSays("\u{9d}", "text ?");
    try expectSays("\u{e9}", "text \u{e9}");
    // A pasted run is described whole; its controls are not passed on.
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try describe(&w, "a\u{9b}2J\u{9d}0;x\u{9c}b");
    try std.testing.expectEqualStrings("text a?2J?0;x?b", w.buffered());
    try expectSays("\x9b", "bytes that are not UTF-8");
}
