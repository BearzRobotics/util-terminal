// SPDX-License-Identifier: GPL-2.0-or-later
//! hints: pick URLs, paths and other text out of terminal output by typing a
//! short label. Thin frontend over `hints/find.zig`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const finder = root.hints.find;
const input = root.tui.input;
const Session = @import("../../terminal/session.zig").Session;

const help_text =
    \\Usage: hints [OPTION]... [FILE]
    \\Show text with a label on each thing worth taking from it; typing a label
    \\writes that thing to standard output. Text comes from FILE, from standard
    \\input, or inside tmux from the current pane.
    \\
    \\  -T, --type=KINDS    comma-separated: url, email, ip, path, hash, number,
    \\                        word, line (default url,email,ip,path,hash)
    \\  -e, --regex=PATTERN find this extended regular expression instead
    \\  -l, --list          write everything found, one per line, and ask nothing
    \\  -m, --multiple      pick several; Enter finishes
    \\  -c, --copy          also copy what is picked to the clipboard (OSC 52)
    \\  -0, --null          end each result with NUL, not newline
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Keys: the label picks (in capitals: pick and copy), PgUp and PgDn scroll,
    \\Esc or Ctrl-C cancels.
    \\
    \\Exit status: 0 something was written; 1 nothing found or nothing picked; 2
    \\usage error; 4 input or terminal error.
    \\
    \\Examples:
    \\  hints -T url build.log | xargs -r xdg-open
    \\
    \\See hints(1) in the manual (man hints).
    \\
;

const max_input = 8 << 20;

/// A thing found: where it is, and which result it is. Equal texts share one.
const Mark = struct { line: usize, start: usize, end: usize, item: usize };

const Found = struct {
    lines: []const []const u8,
    marks: []const Mark,
    /// The different texts, in the order labels are given: last first.
    items: []const []const u8,
};

const Settings = struct {
    kinds: finder.Kinds = finder.default_kinds,
    pattern: ?[]const u8 = null,
};

fn search(ctx: cli.Context, arena: Allocator, text: []const u8, settings: Settings) !Found {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var out: std.ArrayList(u8) = .empty;
        try finder.clean(arena, raw, &out);
        try lines.append(arena, out.items);
    }
    while (lines.items.len > 0 and std.mem.trim(u8, lines.items[lines.items.len - 1], " ").len == 0) _ = lines.pop();

    var compiled: ?core.posixre.Compiled = null;
    defer if (compiled) |*c| c.deinit(ctx.gpa);
    var matcher: ?core.posixre.Finder = null;
    defer if (matcher) |*m| m.deinit();
    if (settings.pattern) |pattern| {
        compiled = try core.posixre.compile(ctx.gpa, pattern, true, false);
        matcher = try core.posixre.Finder.init(ctx.gpa, &compiled.?);
    }

    var marks: std.ArrayList(Mark) = .empty;
    var spans: std.ArrayList(finder.Span) = .empty;
    for (lines.items, 0..) |line, n| {
        spans.clearRetainingCapacity();
        if (matcher) |*m| {
            var at: usize = 0;
            while (at < line.len) {
                const hit = (try m.find(line, at)) orelse break;
                if (hit.end() > hit.start()) {
                    // A match may begin or end inside a character: the whole of it counts.
                    var from = hit.start();
                    while (from > at and from < line.len and line[from] & 0xc0 == 0x80) from -= 1;
                    var to = hit.end();
                    while (to < line.len and line[to] & 0xc0 == 0x80) to += 1;
                    try spans.append(arena, .{ .start = from, .end = to, .kind = .word });
                    at = to;
                } else at = hit.start() + 1;
            }
        } else try finder.find(arena, line, settings.kinds, &spans);
        for (spans.items) |s| try marks.append(arena, .{ .line = n, .start = s.start, .end = s.end, .item = 0 });
    }

    // Number the different texts from the end, where the eyes are.
    var items: std.ArrayList([]const u8) = .empty;
    var seen: std.array_hash_map.String(usize) = .empty;
    var i = marks.items.len;
    while (i > 0) {
        i -= 1;
        const m = &marks.items[i];
        const word = lines.items[m.line][m.start..m.end];
        const entry = try seen.getOrPut(arena, word);
        if (!entry.found_existing) {
            entry.value_ptr.* = items.items.len;
            try items.append(arena, word);
        }
        m.item = entry.value_ptr.*;
    }
    return .{ .lines = lines.items, .marks = marks.items, .items = items.items };
}

pub fn main(ctx: cli.Context) u8 {
    var settings: Settings = .{};
    var list = false;
    var multiple = false;
    var copy = false;
    var end: u8 = '\n';

    var p = getopt.Parser.init(ctx, "hT:e:lmc0", &.{
        .{ .name = "type", .arg = .required, .id = 'T' },
        .{ .name = "regex", .arg = .required, .id = 'e' },
        .{ .name = "list", .id = 'l' },
        .{ .name = "multiple", .id = 'm' },
        .{ .name = "copy", .id = 'c' },
        .{ .name = "null", .id = '0' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "hints (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'T' => {
                settings.kinds = .{};
                var names = std.mem.tokenizeScalar(u8, o.arg.?, ',');
                while (names.next()) |name| settings.kinds.insert(std.meta.stringToEnum(finder.Kind, name) orelse {
                    getopt.usageError(ctx, "unknown type: '{s}'", .{name});
                    return 2;
                });
            },
            'e' => settings.pattern = o.arg.?,
            'l' => list = true,
            'm' => multiple = true,
            'c' => copy = true,
            '0' => end = 0,
            else => unreachable,
        },
    };
    if (p.operands.items.len > 1) {
        getopt.usageError(ctx, "extra operand '{s}'", .{p.operands.items[1]});
        return 2;
    }

    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name: ?[]const u8 = if (p.operands.items.len > 0) p.operands.items[0] else null;
    const text = readText(ctx, arena, name) catch |e| {
        switch (e) {
            error.NoInput => {
                getopt.usageError(ctx, "no text: name a file or pipe text in", .{});
                return 2;
            },
            error.StreamTooLong => safe_text.warn(ctx, "more than 8 MiB of text", .{}),
            else => safe_text.warn(ctx, "{s}: cannot be read", .{name orelse "input"}),
        }
        return 4;
    };
    const found = search(ctx, arena, text, settings) catch |e| {
        if (e == error.BadPattern) {
            getopt.usageError(ctx, "invalid pattern: '{s}'", .{settings.pattern.?});
            return 2;
        }
        safe_text.warn(ctx, "the search failed", .{});
        return 4;
    };
    if (found.items.len == 0) {
        safe_text.warn(ctx, "nothing found", .{});
        return 1;
    }

    var picked: std.ArrayList(usize) = .empty;
    if (list) {
        // In the order of the text.
        var i = found.items.len;
        while (i > 0) {
            i -= 1;
            picked.append(arena, i) catch return 4;
        }
    } else {
        if (found.items.len > finder.max_labels) safe_text.warn(ctx, "only the last {d} of {d} are labelled", .{ finder.max_labels, found.items.len });
        const chosen = choose(ctx, arena, found, multiple, &picked) catch |e| {
            if (e == error.NoTerminal) safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{}) else safe_text.warn(ctx, "terminal I/O failed", .{});
            return 4;
        };
        if (!chosen.any) return 1;
        copy = copy or chosen.copy;
    }

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    for (picked.items) |i| out.interface.print("{s}{c}", .{ found.items[i], end }) catch return 4;
    out.interface.flush() catch return 4;
    if (copy) copyOut(ctx, arena, found, picked.items) catch {
        safe_text.warn(ctx, "cannot copy to the clipboard", .{});
        return 4;
    };
    return 0;
}

fn readText(ctx: cli.Context, arena: Allocator, name: ?[]const u8) ![]const u8 {
    if (name) |n| if (!std.mem.eql(u8, n, "-")) {
        return Io.Dir.cwd().readFileAlloc(ctx.io, n, arena, .limited(max_input));
    };
    const stdin = Io.File.stdin();
    if (name == null and (stdin.isTty(ctx.io) catch false)) {
        const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
        if (hints.multiplexer != .tmux) return error.NoInput;
        const result = try std.process.run(arena, ctx.io, .{
            .argv = &.{ "tmux", "capture-pane", "-p", "-J" },
            .stdout_limit = .limited(max_input),
        });
        if (result.term != .exited or result.term.exited != 0) return error.NoInput;
        return result.stdout;
    }
    var buf: [4096]u8 = undefined;
    var in = stdin.readerStreaming(ctx.io, &buf);
    return in.interface.allocRemaining(arena, .limited(max_input));
}

fn copyOut(ctx: cli.Context, arena: Allocator, found: Found, picked: []const usize) !void {
    var all: std.ArrayList(u8) = .empty;
    for (picked, 0..) |i, n| {
        if (n > 0) try all.append(arena, '\n');
        try all.appendSlice(arena, found.items[i]);
    }
    var request: Io.Writer.Allocating = .init(arena);
    try root.protocol.clipboard.osc52Write(&request.writer, .clipboard, all.items);
    var session = try Session.open(ctx.io);
    defer session.close();
    try session.write(request.written());
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    if (hints.multiplexer == .tmux) {
        var wrapped: Io.Writer.Allocating = .init(arena);
        try root.protocol.passthrough.write(&wrapped.writer, .tmux, request.written());
        try session.write(wrapped.written());
    }
}

/// A screen row: part of a line.
const Row = struct { line: usize, start: usize, end: usize };

/// Cut the lines to the width of the terminal.
fn wrap(arena: Allocator, lines: []const []const u8, cols: usize, out: *std.ArrayList(Row)) !void {
    out.clearRetainingCapacity();
    for (lines, 0..) |line, n| {
        var start: usize = 0;
        var used: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
            const w: usize = root.tui.screen.width(std.unicode.utf8Decode(line[i..][0..len]) catch '?');
            if (used + w > cols) {
                try out.append(arena, .{ .line = n, .start = start, .end = i });
                start = i;
                used = 0;
            }
            used += w;
            i += len;
        }
        try out.append(arena, .{ .line = n, .start = start, .end = line.len });
    }
}

const Chosen = struct { any: bool, copy: bool = false };

const View = struct {
    found: Found,
    rows: []const Row,
    top: usize,
    height: usize,
    typed: []const u8,
    taken: []const usize,
    colour: bool,

    /// One row: the text, found things marked, and each one's label written
    /// over its first characters.
    fn drawRow(v: View, w: *Io.Writer, row: Row) !void {
        const line = v.found.lines[row.line];
        var at = row.start;
        for (v.found.marks) |m| {
            if (m.line != row.line or m.end <= at or m.start >= row.end) continue;
            if (m.item >= finder.max_labels) continue;
            var label_buf: [2]u8 = undefined;
            const label = finder.label(m.item, @min(v.found.items.len, finder.max_labels), &label_buf);
            const taken = std.mem.indexOfScalar(usize, v.taken, m.item) != null;
            if (!taken and !std.mem.startsWith(u8, label, v.typed)) continue;
            if (m.start > at) {
                try w.writeAll(line[at..m.start]);
                at = m.start;
            }
            // The label stands over the start of the thing.
            if (m.start >= row.start) {
                try w.writeAll(if (taken) (if (v.colour) "\x1b[30;42m" else "\x1b[7m") else (if (v.colour) "\x1b[1;30;43m" else "\x1b[1;7m"));
                try w.writeAll(label);
                try w.writeAll("\x1b[0m");
                var skip = label.len;
                while (skip > 0 and at < @min(m.end, row.end)) : (skip -= 1) at += std.unicode.utf8ByteSequenceLength(line[at]) catch 1;
            }
            const stop = @min(m.end, row.end);
            if (stop > at) {
                try w.writeAll(if (v.colour) "\x1b[4;36m" else "\x1b[4m");
                try w.writeAll(line[at..stop]);
                try w.writeAll("\x1b[0m");
                at = stop;
            }
        }
        if (row.end > at) try w.writeAll(line[at..row.end]);
    }

    fn draw(v: View, w: *Io.Writer) !void {
        try w.writeAll("\x1b[H\x1b[2J");
        const shown = v.rows[v.top..@min(v.top + v.height, v.rows.len)];
        for (shown, 0..) |row, y| {
            try w.print("\x1b[{d};1H", .{y + 1});
            try v.drawRow(w, row);
        }
    }
};

/// Show the text and take labels until one thing (or with `multiple`, Enter)
/// ends it.
fn choose(ctx: cli.Context, arena: Allocator, found: Found, multiple: bool, picked: *std.ArrayList(usize)) !Chosen {
    var session = try Session.open(ctx.io);
    defer session.close();
    // The alternate screen, without the cursor or line wrapping.
    try session.write("\x1b[?1049h\x1b[?25l\x1b[?7l");
    defer session.write("\x1b[?7h\x1b[?25h\x1b[?1049l") catch {};

    const colour = cli.getenv(ctx, "NO_COLOR") == null;
    var rows: std.ArrayList(Row) = .empty;
    var cols: usize = 0;
    var height: usize = 0;
    var top: usize = 0;
    var typed: [2]u8 = undefined;
    var typed_len: usize = 0;
    var copy = false;
    // A capital was among the letters of the label being typed.
    var capital = false;
    var dirty = true;
    const count = @min(found.items.len, finder.max_labels);
    while (true) {
        const size = root.terminal.size.query(session.file);
        const new_cols: usize = if (size) |s| s.cols else 80;
        const new_height: usize = if (size) |s| s.rows else 24;
        if (new_cols != cols or new_height != height) {
            cols = @max(new_cols, 2);
            height = @max(new_height, 1);
            try wrap(arena, found.lines, cols, &rows);
            top = rows.items.len -| height;
            dirty = true;
        }
        if (dirty) {
            var out: Io.Writer.Allocating = .init(ctx.gpa);
            defer out.deinit();
            const view: View = .{ .found = found, .rows = rows.items, .top = top, .height = height, .typed = typed[0..typed_len], .taken = picked.items, .colour = colour };
            try view.draw(&out.writer);
            try session.write(out.written());
            dirty = false;
        }

        var buf: [64]u8 = undefined;
        const n = session.read(&buf, 400) catch |e| {
            if (e == error.Interrupted) return .{ .any = false };
            return e;
        };
        var rest: []const u8 = buf[0..n];
        while (input.next(rest)) |parsed| {
            rest = rest[parsed.len..];
            dirty = true;
            switch (parsed.key) {
                .escape => return .{ .any = false },
                .enter => if (multiple) return .{ .any = picked.items.len > 0, .copy = copy },
                .backspace => {
                    typed_len -|= 1;
                    if (typed_len == 0) capital = false;
                },
                .page_up => top -|= height,
                .page_down => top = @min(top + height, rows.items.len -| height),
                .up => top -|= 1,
                .down => top = @min(top + 1, rows.items.len -| height),
                .char => |c| {
                    if (c > 0x7f or !std.ascii.isAlphabetic(@intCast(c))) continue;
                    if (std.ascii.isUpper(@intCast(c))) capital = true;
                    typed[typed_len] = std.ascii.toLower(@intCast(c));
                    typed_len += 1;
                    var possible = false;
                    for (0..count) |i| {
                        var label_buf: [2]u8 = undefined;
                        const label = finder.label(i, count, &label_buf);
                        if (std.mem.eql(u8, label, typed[0..typed_len])) {
                            // Typing a picked label again puts it back.
                            if (std.mem.indexOfScalar(usize, picked.items, i)) |at| {
                                _ = picked.orderedRemove(at);
                            } else try picked.append(arena, i);
                            typed_len = 0;
                            // Only a capital that picked something copies.
                            copy = copy or capital;
                            capital = false;
                            if (!multiple) return .{ .any = true, .copy = copy };
                            possible = true;
                            break;
                        }
                        if (std.mem.startsWith(u8, label, typed[0..typed_len])) possible = true;
                    }
                    if (!possible) {
                        typed_len = 0;
                        capital = false;
                    }
                },
                else => {},
            }
        }
    }
}

test "lines are cut to the width" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var rows: std.ArrayList(Row) = .empty;
    try wrap(arena_state.allocator(), &.{ "abcdef", "", "漢字漢" }, 4, &rows);
    try std.testing.expectEqual(@as(usize, 5), rows.items.len);
    try std.testing.expectEqual(@as(usize, 4), rows.items[0].end);
    try std.testing.expectEqual(@as(usize, 6), rows.items[3].end);
}

test "help text names every option" {
    inline for (.{ "--type", "--regex", "--list", "--multiple", "--copy", "--null" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}
