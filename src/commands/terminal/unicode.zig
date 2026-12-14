// SPDX-License-Identifier: GPL-2.0-or-later
//! unicode: search Unicode characters by name and inspect characters. Thin
//! frontend over `unicode/names.zig`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const json = core.json;
const root = @import("../../root.zig");
const names = root.unicode.names;

const help_text =
    \\Usage: unicode [OPTION]... [QUERY]...
    \\Search Unicode characters by name, or say what characters are.
    \\
    \\A QUERY of the form U+XXXX or U+XXXX..U+YYYY names code points. A single
    \\character, or text with anything outside ASCII, is inspected character by
    \\character. Other words are searched for: a character is listed when each
    \\word begins a word of its name or of another of its names. With no QUERY,
    \\the characters of standard input are inspected.
    \\
    \\Each line is the code point, the character and its name, separated by tabs.
    \\Controls and other characters that would act on the terminal are left out
    \\of the second field.
    \\
    \\  -c, --characters    inspect every QUERY as text
    \\  -s, --search        search for every QUERY, even a single letter
    \\  -l, --long          add category, UTF-8 bytes, block and other names
    \\  -b, --block=NAME    list the characters of a block
    \\      --blocks        list the blocks
    \\  -j, --json          write one JSON object per line
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 something was listed; 1 nothing matched; 2 usage error; 4
    \\input or output error.
    \\
    \\Examples:
    \\  unicode rightwards arrow
    \\  printf 'naïve' | unicode --long
    \\  unicode U+2500..U+257F
    \\
    \\See unicode(1) in the manual (man unicode).
    \\
;

const max_input = 1 << 20;

const Options = struct {
    long: bool = false,
    json: bool = false,
};

pub fn main(ctx: cli.Context) u8 {
    var options: Options = .{};
    var as_text = false;
    var as_search = false;
    var list_blocks = false;
    var block: ?[]const u8 = null;

    var p = getopt.Parser.init(ctx, "hcslb:j", &.{
        .{ .name = "characters", .id = 'c' },
        .{ .name = "search", .id = 's' },
        .{ .name = "long", .id = 'l' },
        .{ .name = "block", .arg = .required, .id = 'b' },
        .{ .name = "blocks", .id = 1100 },
        .{ .name = "json", .id = 'j' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "unicode (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'c' => as_text = true,
            's' => as_search = true,
            'l' => options.long = true,
            'b' => block = o.arg.?,
            1100 => list_blocks = true,
            'j' => options.json = true,
            else => unreachable,
        },
    };
    const operands = p.operands.items;
    if (as_text and as_search) {
        getopt.usageError(ctx, "--characters and --search cannot be used together", .{});
        return 2;
    }
    if ((list_blocks or block != null) and operands.len != 0) {
        getopt.usageError(ctx, "extra operand '{s}'", .{operands[0]});
        return 2;
    }

    var table = names.Table.load(ctx.gpa) catch {
        safe_text.warn(ctx, "cannot read the built-in character table", .{});
        return 4;
    };
    defer table.deinit();

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    var found: usize = 0;
    const status = run(ctx, &table, w, options, .{
        .operands = operands,
        .as_text = as_text,
        .as_search = as_search,
        .list_blocks = list_blocks,
        .block = block,
    }, &found) catch return 4;
    w.flush() catch return 4;
    if (status != 0) return status;
    return if (found > 0) 0 else 1;
}

const Request = struct {
    operands: []const []const u8,
    as_text: bool,
    as_search: bool,
    list_blocks: bool,
    block: ?[]const u8,
};

fn run(ctx: cli.Context, t: *const names.Table, w: *Io.Writer, options: Options, request: Request, found: *usize) !u8 {
    if (request.list_blocks) {
        for (t.blocks) |b| {
            if (options.json) {
                try w.print("{{\"first\":{d},\"last\":{d},\"name\":", .{ b.first, b.last });
                try json.writeString(w, b.name);
                try w.writeAll("}\n");
            } else try w.print("U+{X:0>4}..U+{X:0>4}\t{s}\n", .{ b.first, b.last, b.name });
            found.* += 1;
        }
        return 0;
    }
    if (request.block) |want| {
        const b = for (t.blocks) |b| {
            if (std.ascii.eqlIgnoreCase(b.name, want)) break b;
        } else {
            safe_text.warn(ctx, "no block named '{s}' (see --blocks)", .{want});
            return 1;
        };
        try list(t, w, options, b.first, b.last, found);
        return 0;
    }
    if (request.operands.len == 0) {
        var in_buf: [4096]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(ctx.io, &in_buf);
        const text = in.interface.allocRemaining(ctx.gpa, .limited(max_input)) catch |e| {
            if (e == error.StreamTooLong) safe_text.warn(ctx, "standard input is longer than 1 MiB", .{}) else safe_text.warn(ctx, "cannot read standard input", .{});
            return 4;
        };
        defer ctx.gpa.free(text);
        try inspect(ctx, t, w, options, text, found);
        return 0;
    }

    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(ctx.gpa);
    for (request.operands) |op| {
        if (request.as_search) {
            try words.append(ctx.gpa, op);
        } else if (request.as_text) {
            try inspect(ctx, t, w, options, op, found);
        } else if (codeRange(op)) |range| {
            if (range.first == range.last) {
                try print(t, w, options, range.first);
                found.* += 1;
            } else try list(t, w, options, range.first, range.last, found);
        } else if (isText(op)) {
            try inspect(ctx, t, w, options, op, found);
        } else try words.append(ctx.gpa, op);
    }
    if (words.items.len > 0) {
        for (t.chars) |c| {
            if (!names.matches(c, words.items)) continue;
            try print(t, w, options, c.code);
            found.* += 1;
        }
    }
    return 0;
}

/// Whether an operand is text to inspect rather than a word to search for.
fn isText(op: []const u8) bool {
    if (op.len == 1) return true;
    for (op) |b| if (b >= 0x80 or b < 0x20) return true;
    return false;
}

const CodeRange = struct { first: u21, last: u21 };

/// "U+41" or "U+41..U+5A" (also with "-" between).
fn codeRange(op: []const u8) ?CodeRange {
    var first = op;
    var last: ?[]const u8 = null;
    if (std.mem.indexOf(u8, op, "..")) |i| {
        first = op[0..i];
        last = op[i + 2 ..];
    } else if (std.mem.indexOfScalar(u8, op, '-')) |i| {
        first = op[0..i];
        last = op[i + 1 ..];
    }
    const a = codePoint(first) orelse return null;
    const b = if (last) |l| codePoint(l) orelse return null else a;
    return if (a <= b) .{ .first = a, .last = b } else null;
}

fn codePoint(s: []const u8) ?u21 {
    if (s.len < 3 or std.ascii.toUpper(s[0]) != 'U' or s[1] != '+') return null;
    for (s[2..]) |c| if (!std.ascii.isHex(c)) return null;
    const v = std.fmt.parseInt(u32, s[2..], 16) catch return null;
    return if (v <= 0x10FFFF) @intCast(v) else null;
}

/// Characters of a range that have a name or are otherwise assigned.
fn list(t: *const names.Table, w: *Io.Writer, options: Options, first: u21, last: u21, found: *usize) !void {
    var code: u32 = first;
    var name_buf: [64]u8 = undefined;
    while (code <= last) : (code += 1) {
        const c = t.get(@intCast(code), &name_buf);
        if (c.name.len == 0) continue;
        try print(t, w, options, c.code);
        found.* += 1;
    }
}

fn inspect(ctx: cli.Context, t: *const names.Table, w: *Io.Writer, options: Options, text: []const u8, found: *usize) !void {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const code: ?u21 = if (n == 0 or i + n > text.len) null else std.unicode.utf8Decode(text[i..][0..n]) catch null;
        if (code) |c| {
            try print(t, w, options, c);
            found.* += 1;
            i += n;
        } else {
            safe_text.warn(ctx, "byte 0x{X:0>2} is not valid UTF-8", .{text[i]});
            i += 1;
        }
    }
}

fn print(t: *const names.Table, w: *Io.Writer, options: Options, code: u21) !void {
    var name_buf: [64]u8 = undefined;
    const c = t.get(code, &name_buf);
    var bytes: [4]u8 = undefined;
    // Surrogates have no UTF-8 form.
    const len: usize = std.unicode.utf8Encode(code, &bytes) catch 0;
    const shown: []const u8 = if (c.printable()) bytes[0..len] else "";
    const block = if (t.blockOf(code)) |b| b.name else "";

    if (options.json) {
        try w.print("{{\"code\":{d},\"character\":", .{code});
        try json.writeString(w, shown);
        try w.writeAll(",\"name\":");
        try json.writeString(w, c.name);
        try w.print(",\"category\":\"{s}\",\"utf8\":\"", .{c.category});
        try hexBytes(w, bytes[0..len]);
        try w.writeAll("\",\"block\":");
        try json.writeString(w, block);
        try w.writeAll(",\"aliases\":[");
        var it = std.mem.tokenizeScalar(u8, c.aliases, ';');
        var first = true;
        while (it.next()) |alias| {
            if (!first) try w.writeByte(',');
            first = false;
            try json.writeString(w, alias);
        }
        try w.writeAll("]}\n");
        return;
    }
    // A combining mark is shown on a dotted circle.
    try w.print("U+{X:0>4}\t{s}{s}\t{s}", .{ code, if (c.combining()) "\u{25CC}" else "", shown, c.name });
    if (options.long) {
        try w.print("\t{s}\t", .{c.category});
        try hexBytes(w, bytes[0..len]);
        try w.print("\t{s}\t{s}", .{ block, c.aliases });
    }
    try w.writeByte('\n');
}

fn hexBytes(w: *Io.Writer, bytes: []const u8) !void {
    for (bytes, 0..) |b, i| try w.print("{s}{X:0>2}", .{ if (i > 0) " " else "", b });
}

test "code points and ranges" {
    try std.testing.expectEqual(@as(u21, 0x41), codeRange("U+41").?.first);
    try std.testing.expectEqual(@as(u21, 0x5A), codeRange("u+41..U+5a").?.last);
    try std.testing.expectEqual(@as(u21, 0x5A), codeRange("U+41-U+5A").?.last);
    try std.testing.expect(codeRange("arrow") == null);
    try std.testing.expect(codeRange("up-down") == null);
    try std.testing.expect(codeRange("U+110000") == null);
    try std.testing.expect(codeRange("U+5A..U+41") == null);
}

test "help text names every option" {
    inline for (.{ "--characters", "--search", "--long", "--block", "--blocks", "--json" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}
