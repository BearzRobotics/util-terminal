// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! File records between programs: the `--json` and `--json-in` rules shared
//! with util-core and util-unix (docs/decisions/0011-json-pipeline.md).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("safe_text.zig");
const getopt = core.getopt;

/// The option id of `--json-in` in every command that has it.
pub const json_in_id = 1900;

const max_input = 256 * 1024 * 1024;

// ---- writing ----

pub const Json = enum { array, lines };

/// The value of `--json[=array|lines]`; null (and a message) if it is wrong.
pub fn jsonValue(ctx: cli.Context, arg: ?[]const u8) ?Json {
    const value = arg orelse return .array;
    return std.meta.stringToEnum(Json, value) orelse {
        getopt.usageError(ctx, "invalid argument for --json: '{s}' (use array or lines)", .{value});
        return null;
    };
}

/// Before the first record.
pub fn begin(w: *Io.Writer, json: ?Json) Io.Writer.Error!void {
    if (json == .array) try w.writeByte('[');
}

/// Before each record; `first` says whether it is the first.
pub fn separate(w: *Io.Writer, json: ?Json, first: bool) Io.Writer.Error!void {
    if (json == .array and !first) try w.writeByte(',');
}

/// After each record. A line is handed on at once.
pub fn finish(w: *Io.Writer, json: ?Json) Io.Writer.Error!void {
    if (json != .lines) return;
    try w.writeByte('\n');
    try w.flush();
}

/// After the last record.
pub fn end(w: *Io.Writer, json: ?Json) Io.Writer.Error!void {
    if (json == .array) try w.writeAll("]\n");
}

/// The keys that name a file: `"path"`, null for standard input (`-`), and
/// for a name that is not UTF-8 also `"path_bytes"`, all its bytes in hex.
pub fn writePath(w: *Io.Writer, path: []const u8) Io.Writer.Error!void {
    if (std.mem.eql(u8, path, "-")) return w.writeAll("\"path\":null");
    try w.writeAll("\"path\":");
    try core.json.writeString(w, path);
    // Also for a name that holds U+FFFD itself: a reader cannot otherwise tell
    // it from a name that lost bytes.
    if (std.unicode.utf8ValidateSlice(path) and std.mem.indexOf(u8, path, "\u{fffd}") == null) return;
    try w.writeAll(",\"path_bytes\":\"");
    for (path) |c| try w.print("{x:0>2}", .{c});
    try w.writeByte('"');
}

// ---- reading ----

pub const Options = struct {
    /// The command writes, changes or deletes files, so a name that has lost
    /// bytes is refused rather than tried.
    changes_files: bool = false,
    /// The command takes a single file.
    one: bool = false,
    /// An interactive viewer, which says when it has nothing to show.
    viewer: bool = false,
    /// The exit status when there are no records.
    nothing: u8 = 0,
};

pub const Operands = union(enum) {
    files: []const []const u8,
    /// Do nothing more and exit with this status.
    exit: u8,
};

/// The exit status if `count` records are not what a command with `o` takes.
fn refusal(count: usize, o: Options) ?u8 {
    if (count == 0) return if (o.viewer) 1 else o.nothing;
    if (o.one and count > 1) return 2;
    return null;
}

/// The files to work on: `given`, or with `json_in` those named by the
/// records on standard input. Strings are from `arena` or `given`.
pub fn operands(ctx: cli.Context, arena: Allocator, given: []const []const u8, json_in: bool, o: Options) Operands {
    if (!json_in) return .{ .files = given };
    if (given.len != 0) {
        getopt.usageError(ctx, "--json-in takes the files from standard input, not '{s}'", .{given[0]});
        return .{ .exit = 2 };
    }
    var buffer: [4096]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(ctx.io, &buffer);
    const bytes = stdin.interface.allocRemaining(arena, .limited(max_input)) catch {
        safe_text.warn(ctx, "standard input: cannot be read (or is larger than 256 MiB)", .{});
        return .{ .exit = 4 };
    };
    var bad: usize = 0;
    const files = parse(arena, bytes, o.changes_files, &bad) catch |e| {
        switch (e) {
            error.OutOfMemory => safe_text.warn(ctx, "out of memory", .{}),
            error.InvalidJson => safe_text.warn(ctx, "standard input: not JSON records (an array, or one object a line)", .{}),
            error.NoPath => safe_text.warn(ctx, "standard input: record {d} has no usable path", .{bad}),
            error.LossyPath => safe_text.warn(ctx, "standard input: record {d}: its name has lost bytes and there is no path_bytes", .{bad}),
        }
        return .{ .exit = if (e == error.OutOfMemory) 4 else 2 };
    };
    if (refusal(files.len, o)) |status| {
        if (files.len > 1)
            safe_text.warn(ctx, "standard input names {d} files; one is taken", .{files.len})
        else if (o.viewer)
            safe_text.warn(ctx, "nothing to show", .{});
        return .{ .exit = status };
    }
    return .{ .files = files };
}

pub const ParseError = error{ OutOfMemory, InvalidJson, NoPath, LossyPath };

/// The records of `bytes`: one array, or one object a line.
fn values(arena: Allocator, bytes: []const u8) ParseError![]const std.json.Value {
    const text = std.mem.trim(u8, bytes, " \t\r\n");
    if (text.len == 0) return &.{};
    if (text[0] == '[') {
        const all = try oneValue(arena, text);
        return if (all == .array) all.array.items else error.InvalidJson;
    }
    var list: std.ArrayList(std.json.Value) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) try list.append(arena, try oneValue(arena, trimmed));
    }
    return list.items;
}

fn oneValue(arena: Allocator, text: []const u8) ParseError!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
}

/// The file each record names, in order. Summary records (`"total": true`)
/// are passed over. `bad` is set to the number of the record at fault.
pub fn parse(arena: Allocator, bytes: []const u8, changes_files: bool, bad: *usize) ParseError![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    for (try values(arena, bytes), 1..) |record, number| {
        bad.* = number;
        if (record != .object) return error.NoPath;
        const o = record.object;
        if (o.get("total")) |t| if (t == .bool and t.bool) continue;
        var name: []const u8 = undefined;
        if (o.get("path_bytes")) |raw| {
            const hex = if (raw == .string) raw.string else return error.NoPath;
            if (hex.len % 2 != 0) return error.NoPath;
            const out = try arena.alloc(u8, hex.len / 2);
            name = std.fmt.hexToBytes(out, hex) catch return error.NoPath;
        } else {
            const path = o.get("path") orelse return error.NoPath;
            if (path != .string) return error.NoPath;
            name = path.string;
            if (changes_files and std.mem.indexOf(u8, name, "\u{fffd}") != null) return error.LossyPath;
        }
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return error.NoPath;
        // A file called "-" is not standard input.
        try files.append(arena, if (std.mem.eql(u8, name, "-")) "./-" else name);
    }
    return files.items;
}

/// `bytes` as one array, for readers that expect that: records given one a
/// line are joined. Anything else is returned unchanged.
pub fn asArray(arena: Allocator, bytes: []const u8) []const u8 {
    const text = std.mem.trim(u8, bytes, " \t\r\n");
    if (text.len == 0 or text[0] != '{') return bytes;
    var out: std.ArrayList(u8) = .empty;
    out.append(arena, '[') catch return bytes;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (!first) out.append(arena, ',') catch return bytes;
        first = false;
        out.appendSlice(arena, trimmed) catch return bytes;
    }
    out.append(arena, ']') catch return bytes;
    return out.items;
}

test "records name files, as an array or one a line" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bad: usize = 0;
    const array = try parse(a, " [{\"path\":\"a b\",\"size\":1},\n {\"total\":true,\"size\":9}, {\"path\":\"-\"}]\n", false, &bad);
    try t.expectEqual(@as(usize, 2), array.len);
    try t.expectEqualStrings("a b", array[0]);
    try t.expectEqualStrings("./-", array[1]);
    const lines = try parse(a, "{\"path\":\"x\"}\n\n{\"path\":\"bad\u{fffd}\",\"path_bytes\":\"626164ff\"}\n", true, &bad);
    try t.expectEqualStrings("x", lines[0]);
    try t.expectEqualStrings("bad\xff", lines[1]);
    try t.expectEqual(@as(usize, 0), (try parse(a, "", false, &bad)).len);
    try t.expectEqual(@as(usize, 0), (try parse(a, "[]", false, &bad)).len);
}

test "what is refused" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bad: usize = 0;
    try t.expectError(error.InvalidJson, parse(a, "a.png\n", false, &bad));
    try t.expectError(error.InvalidJson, parse(a, "[{\"path\":\"a\"}", false, &bad));
    try t.expectError(error.NoPath, parse(a, "{\"path\":\"a\"}\n{\"name\":\"b\"}", false, &bad));
    try t.expectEqual(@as(usize, 2), bad);
    for ([_][]const u8{ "{\"path\":null}", "{\"path\":\"\"}", "{\"path\":\"a\\u0000b\"}", "{\"path_bytes\":\"6\"}", "{\"path_bytes\":\"zz\"}", "{\"path\":\"a\",\"path_bytes\":null}", "[[]]", "[1]" }) |s| {
        try t.expectError(error.NoPath, parse(a, s, false, &bad));
    }
    try t.expectError(error.LossyPath, parse(a, "{\"path\":\"a\u{fffd}\"}", true, &bad));
    _ = try parse(a, "{\"path\":\"a\u{fffd}\"}", false, &bad);
}

test "writing a name" {
    const t = std.testing;
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writePath(&w, "é.png");
    try t.expectEqualStrings("\"path\":\"é.png\"", w.buffered());
    w = .fixed(&buf);
    try writePath(&w, "a\xff");
    try t.expectEqualStrings("\"path\":\"a\\ufffd\",\"path_bytes\":\"61ff\"", w.buffered());
    w = .fixed(&buf);
    try writePath(&w, "-");
    try t.expectEqualStrings("\"path\":null", w.buffered());
}

test "no records, or too many, end with the documented status" {
    const t = std.testing;
    try t.expectEqual(1, refusal(0, .{ .viewer = true }));
    try t.expectEqual(0, refusal(0, .{ .nothing = 0 }));
    try t.expectEqual(2, refusal(2, .{ .one = true }));
    try t.expectEqual(null, refusal(2, .{}));
}

test "one object a line becomes an array" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("[{\"a\":1},{\"b\":2}]", asArray(arena.allocator(), "{\"a\":1}\n\n{\"b\":2}\r\n"));
    try std.testing.expectEqualStrings("[1]", asArray(arena.allocator(), "[1]"));
}
