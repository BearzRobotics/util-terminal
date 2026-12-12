// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The one way this project shows untrusted text (file names, tags, messages
//! that quote them) on a terminal or in a line of output meant for people.
//!
//! What is replaced by `?`, one `?` per character: C0 controls (ESC, BEL,
//! newline ...), DEL, the C1 controls U+0080 to U+009F (a terminal that honours
//! them takes U+009B as CSI and U+009D as OSC), and every byte that is not part
//! of valid UTF-8 (a raw 0x9B is CSI on the same terminals). Everything else
//! is kept byte for byte. A tab becomes a space or a `?`, as the caller asks.
//!
//! Output that scripts read exactly (`--null`, JSON) must not go through here.

const std = @import("std");
const Io = std.Io;
const cli = @import("util_core").cli;

/// What a tab becomes: callers that show prose use a space, callers whose
/// output is split at tabs (lists, tables) show it as `?`.
pub const Tab = enum { space, mark };

/// Why a program that reads media could not read `path`: a name that is not
/// there or is a folder is said so, whatever the other program answered.
pub fn whyNotReadable(ctx: cli.Context, path: []const u8) []const u8 {
    const stat = Io.Dir.cwd().statFile(ctx.io, path, .{}) catch |e| return switch (e) {
        error.FileNotFound => "no such file",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        else => "not a readable media file",
    };
    return if (stat.kind == .directory) "is a directory" else "not a readable media file";
}

/// One step through `s` at `i`: the length of the character there and whether
/// it may be shown as it is. An invalid or truncated byte is a step of 1.
const Step = struct { len: usize, ok: bool };

fn step(s: []const u8, i: usize) Step {
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return .{ .len = 1, .ok = false };
    if (i + n > s.len) return .{ .len = 1, .ok = false };
    const cp = std.unicode.utf8Decode(s[i..][0..n]) catch return .{ .len = 1, .ok = false };
    return .{ .len = n, .ok = !(cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) };
}

/// The byte shown for the control `c` (a tab, or anything else unsafe).
fn replacement(c: u8, tab: Tab) u8 {
    return if (c == '\t' and tab == .space) ' ' else '?';
}

/// Write `s` as described above.
pub fn write(w: *Io.Writer, s: []const u8, tab: Tab) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const st = step(s, i);
        if (st.ok) try w.writeAll(s[i..][0..st.len]) else try w.writeByte(replacement(s[i], tab));
        i += st.len;
    }
}

/// `write` with a space for a tab (prose).
pub fn writeSafe(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    return write(w, s, .space);
}

/// Copy `s` into `out` as described above and return the part used. The copy
/// is never longer than `s` (a replaced character shrinks to one byte), and it
/// stops before a character that does not fit: a cut never splits one. `out`
/// may be `s` itself (cleaning in place): the copy never runs ahead of the read.
pub fn copy(out: []u8, s: []const u8, tab: Tab) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const st = step(s, i);
        const size: usize = if (st.ok) st.len else 1;
        if (n + size > out.len) break;
        if (st.ok) std.mem.copyForwards(u8, out[n..][0..st.len], s[i..][0..st.len]) else out[n] = replacement(s[i], tab);
        n += size;
        i += st.len;
    }
    return out[0..n];
}

/// A copy of `s` made with `copy`, owned by the caller.
pub fn dupe(gpa: std.mem.Allocator, s: []const u8, tab: Tab) std.mem.Allocator.Error![]u8 {
    const buf = try gpa.alloc(u8, s.len);
    errdefer gpa.free(buf);
    return gpa.realloc(buf, copy(buf, s, tab).len);
}

/// Whether standard output is a terminal, that is, whether what is written
/// there is read by a person (and so may be attacked) and not by a program.
pub fn stdoutIsTerminal(ctx: cli.Context) bool {
    return Io.File.stdout().isTty(ctx.io) catch false;
}

/// Write `name` and a newline, as a result a command prints for the next one
/// in a pipeline: exact when `clean` is false, cleaned (`write`, tabs as
/// `?`) when a person reads it. Callers pass `stdoutIsTerminal`.
pub fn writeLine(w: *Io.Writer, name: []const u8, clean: bool) Io.Writer.Error!void {
    if (clean) try write(w, name, .mark) else try w.writeAll(name);
    try w.writeByte('\n');
}

/// The tuple type of `Args` with every string made a plain `[]const u8`.
fn Cleaned(comptime Args: type) type {
    const field_types = @typeInfo(Args).@"struct".field_types;
    var types: [field_types.len]type = undefined;
    for (field_types, 0..) |T, k| types[k] = if (isString(T)) []const u8 else switch (T) {
        // A literal number has no run-time type to be passed on in.
        comptime_int => i64,
        comptime_float => f64,
        else => T,
    };
    return @Tuple(&types);
}

fn isString(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    const p = info.pointer;
    if (p.size == .slice) return p.child == u8;
    if (p.size == .one) {
        const child = @typeInfo(p.child);
        return child == .array and child.array.child == u8;
    }
    return false;
}

/// `cli.warn` for messages that quote names from outside (paths, tags, the
/// words of another program): each string argument is cleaned first, so that
/// stderr cannot be made to run a control sequence. The format string is ours
/// and is passed on unchanged, as `cli.warn` judges it (and not its
/// arguments) to tell what the message is about.
pub fn warn(ctx: cli.Context, comptime fmt: []const u8, args: anytype) void {
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    cli.warn(ctx, fmt, cleanArgs(arena.allocator(), args));
}

/// `args` with every string cleaned by `copy` (tabs as `?`), in memory from
/// `gpa`; other arguments are passed on as they are.
fn cleanArgs(gpa: std.mem.Allocator, args: anytype) Cleaned(@TypeOf(args)) {
    var cleaned: Cleaned(@TypeOf(args)) = undefined;
    inline for (@typeInfo(@TypeOf(args)).@"struct".field_types, 0..) |T, k| {
        if (comptime isString(T)) {
            // On failure to allocate, show nothing of the name rather than it raw.
            cleaned[k] = dupe(gpa, @as([]const u8, args[k]), .mark) catch "?";
        } else cleaned[k] = args[k];
    }
    return cleaned;
}

test "warn arguments: strings are cleaned, numbers and the rest are not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c = cleanArgs(arena.allocator(), .{ "lit\x1b", @as([]const u8, "a\u{9b}2J"), @as(u32, 7), @errorName(error.OutOfMemory) });
    try std.testing.expectEqualStrings("lit?", c[0]);
    try std.testing.expectEqualStrings("a?2J", c[1]);
    try std.testing.expectEqual(@as(u32, 7), c[2]);
    try std.testing.expectEqualStrings("OutOfMemory", c[3]);
}

/// Hostile names and what every place that shows them must make of them
/// (tabs excluded: callers differ). The tests of each call site walk this
/// table, so a site that keeps its own rules fails here.
pub const hostile = [_]struct { in: []const u8, out: []const u8 }{
    .{ .in = "plain.png", .out = "plain.png" },
    .{ .in = "caf\u{e9} \u{4e2d}\u{6587}.png", .out = "caf\u{e9} \u{4e2d}\u{6587}.png" },
    .{ .in = "a\x1b[2Jb", .out = "a?[2Jb" },
    .{ .in = "a\x1b]0;pwn\x07b", .out = "a?]0;pwn?b" },
    .{ .in = "a\u{9b}2Jb", .out = "a?2Jb" },
    .{ .in = "a\u{9d}0;x\u{9c}b", .out = "a?0;x?b" },
    .{ .in = "a\x9b2Jb", .out = "a?2Jb" },
    .{ .in = "a\xc3", .out = "a?" },
    .{ .in = "x\xff\xfey", .out = "x??y" },
    .{ .in = "a\x7fb\nc", .out = "a?b?c" },
};

/// Fail unless `f` (a site's own cleaning, text in, text out) gives `hostile`'s answers.
pub fn expectHostileCleaned(f: *const fn (in: []const u8, out: []u8) []const u8) !void {
    for (hostile) |c| {
        var buf: [128]u8 = undefined;
        try std.testing.expectEqualStrings(c.out, f(c.in, &buf));
    }
}

test "table: what is replaced and what is kept" {
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "plain.png", .out = "plain.png" },
        .{ .in = "caf\u{e9} \u{4e2d}\u{6587}.png", .out = "caf\u{e9} \u{4e2d}\u{6587}.png" },
        .{ .in = "a\x1b[2Jb", .out = "a?[2Jb" },
        .{ .in = "a\x1b]0;pwn\x07b", .out = "a?]0;pwn?b" },
        .{ .in = "a\u{9b}2Jb", .out = "a?2Jb" },
        .{ .in = "a\u{9d}0;x\u{9c}b", .out = "a?0;x?b" },
        .{ .in = "a\x9b2Jb", .out = "a?2Jb" },
        .{ .in = "a\xc3", .out = "a?" },
        .{ .in = "x\xff\xfey", .out = "x??y" },
        .{ .in = "a\x7fb\nc\td", .out = "a?b?c?d" },
        .{ .in = "\u{a0}\u{9f}", .out = "\u{a0}?" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(c.out, copy(&buf, c.in, .mark));
        var w = Io.Writer.fixed(&buf);
        try write(&w, c.in, .mark);
        try std.testing.expectEqualStrings(c.out, w.buffered());
    }
}

test "table: tabs follow the caller's choice" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a b", copy(&buf, "a\tb", .space));
    try std.testing.expectEqualStrings("a?b", copy(&buf, "a\tb", .mark));
}

test "table: a copy never splits a character at the cut" {
    var buf: [3]u8 = undefined;
    // "é" is two bytes: only one fits after "a" in three bytes, two do not.
    try std.testing.expectEqualStrings("a\u{e9}", copy(&buf, "a\u{e9}\u{e9}", .mark));
    var small: [1]u8 = undefined;
    try std.testing.expectEqualStrings("", copy(&small, "\u{e9}", .mark));
}

test "safe_text dupe is owned and cleaned" {
    const d = try dupe(std.testing.allocator, "a\u{9b}2J", .mark);
    defer std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("a?2J", d);
}
