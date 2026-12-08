// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The two ways a program asks a terminal for the clipboard: OSC 52 (text,
//! from xterm) and Kitty's OSC 5522 (any MIME type, with answers). Writers for
//! the requests and a reader for the replies; no I/O of its own.

const std = @import("std");
const Io = std.Io;
const b64 = std.base64.standard;

pub const Selection = enum { clipboard, primary };

/// Bytes of data in one Kitty packet, before encoding.
const chunk = 4096;
const st = "\x1b\\";

fn encode(w: *Io.Writer, data: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    var out: [b64.Encoder.calcSize(3072)]u8 = undefined;
    while (i < data.len) : (i += 3072) {
        try w.writeAll(b64.Encoder.encode(&out, data[i..@min(i + 3072, data.len)]));
    }
}

fn letter(s: Selection) u8 {
    return if (s == .primary) 'p' else 'c';
}

pub fn osc52Write(w: *Io.Writer, selection: Selection, data: []const u8) Io.Writer.Error!void {
    try w.print("\x1b]52;{c};", .{letter(selection)});
    try encode(w, data);
    try w.writeAll(st);
}

/// Empty data clears the selection in xterm, Kitty and Ghostty (checked);
/// some terminals ignore it.
pub fn osc52Clear(w: *Io.Writer, selection: Selection) Io.Writer.Error!void {
    try w.print("\x1b]52;{c};" ++ st, .{letter(selection)});
}

pub fn osc52Query(w: *Io.Writer, selection: Selection) Io.Writer.Error!void {
    try w.print("\x1b]52;{c};?" ++ st, .{letter(selection)});
}

/// Ask whether the Kitty protocol is there (mode 5522), then for the device
/// attributes, which every terminal answers.
pub const kitty_probe = "\x1b[?5522$p\x1b[c";

pub const Probe = enum { waiting, kitty, other };

pub fn probeResult(replies: []const u8) Probe {
    var i: usize = 0;
    var kitty = false;
    while (std.mem.indexOfPos(u8, replies, i, "\x1b[?")) |at| {
        var end = at + 3;
        while (end < replies.len and (replies[end] < 0x40 or replies[end] > 0x7e)) end += 1;
        if (end == replies.len) return .waiting;
        const params = replies[at + 3 .. end];
        // "?5522;Ps$y" with Ps other than 0 (not recognised) or 4 (never).
        if (replies[end] == 'y' and std.mem.startsWith(u8, params, "5522;") and params.len > 5) {
            kitty = params[5] >= '1' and params[5] <= '3';
        }
        if (replies[end] == 'c') return if (kitty) .kitty else .other;
        i = end;
    }
    return .waiting;
}

fn location(s: Selection) []const u8 {
    return if (s == .primary) ":loc=primary" else "";
}

pub fn kittyWrite(w: *Io.Writer, selection: Selection, mime: []const u8, data: []const u8) Io.Writer.Error!void {
    try w.print("\x1b]5522;type=write{s}" ++ st, .{location(selection)});
    var i: usize = 0;
    while (i < data.len) : (i += chunk) {
        try w.writeAll("\x1b]5522;type=wdata:mime=");
        try encode(w, mime);
        try w.writeByte(';');
        try encode(w, data[i..@min(i + chunk, data.len)]);
        try w.writeAll(st);
    }
    try w.writeAll("\x1b]5522;type=wdata" ++ st);
}

/// Ask for one MIME type, or with "." for the list of types.
pub fn kittyRead(w: *Io.Writer, selection: Selection, mime: []const u8) Io.Writer.Error!void {
    try w.print("\x1b]5522;type=read{s};", .{location(selection)});
    try encode(w, mime);
    try w.writeAll(st);
}

/// The next complete OSC sequence in `bytes`: its body (without introducer
/// and terminator) and where to go on from. Null when none is complete.
pub fn nextOsc(bytes: []const u8) ?struct { body: []const u8, end: usize } {
    const start = std.mem.indexOf(u8, bytes, "\x1b]") orelse return null;
    var i = start + 2;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == 0x07) return .{ .body = bytes[start + 2 .. i], .end = i + 1 };
        if (bytes[i] == 0x1b) {
            if (i + 1 == bytes.len) return null;
            if (bytes[i + 1] == '\\') return .{ .body = bytes[start + 2 .. i], .end = i + 2 };
        }
    }
    return null;
}

pub const Reply = union(enum) {
    /// A read has been granted and data follows.
    started,
    /// More of the data asked for.
    data,
    /// Everything has arrived, or a write has been taken.
    done,
    /// The terminal's error word, such as EPERM.
    failed: []const u8,
    /// Not a clipboard reply.
    other,
};

/// Read one OSC body, adding any data it carries to `out`.
pub fn take(gpa: std.mem.Allocator, body: []const u8, out: *std.ArrayList(u8)) error{ OutOfMemory, BadReply }!Reply {
    var fields = std.mem.splitScalar(u8, body, ';');
    const code = fields.first();
    if (std.mem.eql(u8, code, "52")) {
        _ = fields.next() orelse return .other;
        try decode(gpa, fields.rest(), out);
        return .done;
    }
    if (!std.mem.eql(u8, code, "5522")) return .other;
    var pairs = std.mem.splitScalar(u8, fields.next() orelse return .other, ':');
    var status: []const u8 = "";
    while (pairs.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "status=")) status = pair["status=".len..];
    }
    if (std.mem.eql(u8, status, "OK")) return .started;
    if (std.mem.eql(u8, status, "DONE")) return .done;
    if (std.mem.eql(u8, status, "DATA")) {
        try decode(gpa, fields.rest(), out);
        return .data;
    }
    return if (status.len > 0) .{ .failed = status } else .other;
}

fn decode(gpa: std.mem.Allocator, text: []const u8, out: *std.ArrayList(u8)) error{ OutOfMemory, BadReply }!void {
    const trimmed = std.mem.trimEnd(u8, text, "=");
    const decoder = std.base64.standard_no_pad.Decoder;
    const n = decoder.calcSizeForSlice(trimmed) catch return error.BadReply;
    const into = try out.addManyAsSlice(gpa, n);
    decoder.decode(into, trimmed) catch return error.BadReply;
}

test "OSC 52 requests" {
    var buf: [100]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try osc52Write(&w, .clipboard, "hello");
    try osc52Query(&w, .primary);
    try std.testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x1b\\\x1b]52;p;?\x1b\\", w.buffered());
}

test "long data is one OSC 52 sequence" {
    const long: [10000]u8 = @splat('x');
    const data: []const u8 = &long;
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try osc52Write(&out.writer, .clipboard, data);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    const osc = nextOsc(out.written()).?;
    try std.testing.expect(try take(std.testing.allocator, osc.body, &got) == .done);
    try std.testing.expectEqualStrings(data, got.items);
}

test "Kitty packets" {
    var buf: [200]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try kittyWrite(&w, .primary, "text/plain", "hi");
    try std.testing.expectEqualStrings(
        "\x1b]5522;type=write:loc=primary\x1b\\\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;aGk=\x1b\\\x1b]5522;type=wdata\x1b\\",
        w.buffered(),
    );
}

test "replies" {
    const gpa = std.testing.allocator;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    const bytes = "junk\x1b]5522;type=read:status=OK\x1b\\\x1b]5522;type=read:status=DATA:mime=dA==;aGk=\x07\x1b]5522;type=write:status=EPERM\x1b\\\x1b]52;c;part";
    var rest: []const u8 = bytes;
    var seen: usize = 0;
    while (nextOsc(rest)) |osc| : (seen += 1) {
        const r = try take(gpa, osc.body, &got);
        if (seen == 0) try std.testing.expect(r == .started);
        if (seen == 1) try std.testing.expect(r == .data);
        if (seen == 2) try std.testing.expectEqualStrings("EPERM", r.failed);
        rest = rest[osc.end..];
    }
    try std.testing.expectEqual(@as(usize, 3), seen);
    try std.testing.expectEqualStrings("hi", got.items);
    try std.testing.expectError(error.BadReply, take(gpa, "52;c;!!!!", &got));
}

test "probe" {
    try std.testing.expectEqual(Probe.waiting, probeResult("\x1b[?5522;2$y"));
    try std.testing.expectEqual(Probe.kitty, probeResult("\x1b[?5522;2$y\x1b[?62;4c"));
    try std.testing.expectEqual(Probe.other, probeResult("\x1b[?5522;0$y\x1b[?62c"));
    try std.testing.expectEqual(Probe.other, probeResult("\x1b[?62;22c"));
}
