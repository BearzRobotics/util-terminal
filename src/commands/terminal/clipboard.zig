// SPDX-License-Identifier: GPL-2.0-or-later
//! clipboard: copy to and paste from the clipboard of the machine the terminal
//! runs on. Thin frontend over `protocol/clipboard.zig`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const protocol = root.protocol.clipboard;
const passthrough = root.protocol.passthrough;
const Session = @import("../../terminal/session.zig").Session;

const help_text =
    \\Usage: clipboard copy [OPTION]... [FILE]
    \\       clipboard paste [OPTION]...
    \\       clipboard types [OPTION]...
    \\       clipboard clear [OPTION]...
    \\Use the clipboard through the terminal, which also works over SSH.
    \\
    \\copy takes FILE, or standard input. paste writes to standard output; on a
    \\terminal, control characters other than newline and tab are shown as '?'.
    \\types lists what the clipboard holds (Kitty protocol only).
    \\
    \\  -p, --primary         use the primary selection
    \\  -n, --trim-newline    copy: leave out one final newline
    \\  -T, --type=MIME       copy or paste this type (Kitty protocol only)
    \\  -P, --protocol=NAME   auto (default), osc52 or kitty
    \\  -t, --timeout=MS      wait at most MS milliseconds for the terminal
    \\                          (1-600000, default 10000)
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\Many terminals ask before letting a program read the clipboard, or do not
    \\let it at all. With OSC 52 the terminal does not say whether a copy was
    \\taken.
    \\
    \\Exit status: 0 done; 1 refused, or the input could not be read; 2 usage
    \\error; 4 terminal I/O error; 5 the terminal did not answer or cannot do it.
    \\
    \\Examples:
    \\  git diff | clipboard copy
    \\  clipboard paste > notes.txt
    \\  clipboard copy --type=image/png shot.png
    \\
    \\See clipboard(1) in the manual (man clipboard).
    \\
;

const max_data = 32 << 20;

const Action = enum { copy, paste, types, clear };
const Wanted = enum { auto, osc52, kitty };

const Options = struct {
    selection: protocol.Selection = .clipboard,
    mime: ?[]const u8 = null,
    protocol: Wanted = .auto,
    timeout_ms: i32 = 10_000,
};

pub fn main(ctx: cli.Context) u8 {
    var o: Options = .{};
    var trim = false;

    var p = getopt.Parser.init(ctx, "hpnT:P:t:", &.{
        .{ .name = "primary", .id = 'p' },
        .{ .name = "trim-newline", .id = 'n' },
        .{ .name = "type", .arg = .required, .id = 'T' },
        .{ .name = "protocol", .arg = .required, .id = 'P' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |opt| switch (opt.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "clipboard (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'p' => o.selection = .primary,
            'n' => trim = true,
            'T' => o.mime = opt.arg.?,
            'P' => o.protocol = std.meta.stringToEnum(Wanted, opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid protocol: '{s}' (use auto, osc52 or kitty)", .{opt.arg.?});
                return 2;
            },
            't' => {
                o.timeout_ms = std.fmt.parseInt(i32, opt.arg.?, 10) catch 0;
                if (o.timeout_ms < 1 or o.timeout_ms > 600_000) {
                    getopt.usageError(ctx, "invalid timeout: '{s}'", .{opt.arg.?});
                    return 2;
                }
            },
            else => unreachable,
        },
    };
    const operands = p.operands.items;
    if (operands.len == 0) {
        getopt.usageError(ctx, "say what to do: copy, paste, types or clear", .{});
        return 2;
    }
    const action = std.meta.stringToEnum(Action, operands[0]) orelse {
        getopt.usageError(ctx, "unknown action '{s}' (use copy, paste, types or clear)", .{operands[0]});
        return 2;
    };
    const allowed: usize = if (action == .copy) 2 else 1;
    if (operands.len > allowed) {
        getopt.usageError(ctx, "extra operand '{s}'", .{operands[allowed]});
        return 2;
    }
    if (o.mime) |m| if (m.len == 0 or m.len > 200) {
        getopt.usageError(ctx, "invalid type: '{s}'", .{m});
        return 2;
    };

    // The data is read before the terminal is touched, so that a prompt in
    // the same pipeline still works.
    var data: []u8 = &.{};
    defer ctx.gpa.free(data);
    if (action == .copy) {
        const name: []const u8 = if (operands.len > 1) operands[1] else "-";
        data = readInput(ctx, name) catch |e| {
            if (e == error.StreamTooLong) safe_text.warn(ctx, "{s}: more than 32 MiB", .{name}) else safe_text.warn(ctx, "{s}: cannot be read", .{name});
            return 1;
        };
    }
    var send: []const u8 = data;
    if (trim and std.mem.endsWith(u8, send, "\n")) send = send[0 .. send.len - 1];

    var session = Session.open(ctx.io) catch {
        safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(ctx.gpa);
    const status = talk(ctx, &session, o, action, send, &got);
    session.close();
    if (status != 0) return status;
    if (action != .paste and action != .types) return 0;
    // Kitty answers a type that is not there with no data and no error.
    if (action == .paste and got.items.len == 0) if (o.mime) |m| {
        safe_text.warn(ctx, "the clipboard has nothing of type {s}", .{m});
        return 1;
    };
    return print(ctx, action, got.items);
}

fn readInput(ctx: cli.Context, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, name, "-")) {
        var buf: [4096]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(ctx.io, &buf);
        return in.interface.allocRemaining(ctx.gpa, .limited(max_data));
    }
    return Io.Dir.cwd().readFileAlloc(ctx.io, name, ctx.gpa, .limited(max_data));
}

/// Whether the terminal has the Kitty protocol.
fn probe(session: *Session, timeout_ms: i32) !bool {
    try session.write(protocol.kitty_probe);
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = try session.read(buf[len..], timeout_ms);
        if (n == 0) break;
        len += n;
        switch (protocol.probeResult(buf[0..len])) {
            .waiting => {},
            .kitty => return true,
            .other => return false,
        }
    }
    return false;
}

fn talk(ctx: cli.Context, session: *Session, o: Options, action: Action, data: []const u8, got: *std.ArrayList(u8)) u8 {
    return exchange(ctx, session, o, action, data, got) catch |e| switch (e) {
        error.Interrupted => 130,
        error.OutOfMemory => blk: {
            safe_text.warn(ctx, "out of memory", .{});
            break :blk 1;
        },
        error.BadReply => blk: {
            safe_text.warn(ctx, "the terminal's reply could not be read", .{});
            break :blk 4;
        },
        else => blk: {
            safe_text.warn(ctx, "terminal I/O failed", .{});
            break :blk 4;
        },
    };
}

fn exchange(ctx: cli.Context, session: *Session, o: Options, action: Action, data: []const u8, got: *std.ArrayList(u8)) !u8 {
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    const multiplexed = hints.multiplexer != .none;
    const needs_kitty = action == .types or o.mime != null;
    var kitty = o.protocol == .kitty;
    // A multiplexer passes the replies of the Kitty protocol to no one.
    if (o.protocol == .auto and !multiplexed) kitty = try probe(session, @min(o.timeout_ms, 1000));
    if (needs_kitty and !kitty) {
        safe_text.warn(ctx, "{s} needs the Kitty clipboard protocol, which this terminal does not offer", .{if (action == .types) "types" else "--type"});
        return 5;
    }

    var request: Io.Writer.Allocating = .init(ctx.gpa);
    defer request.deinit();
    const w = &request.writer;
    const mime = o.mime orelse "text/plain";
    switch (action) {
        .copy, .clear => if (kitty) {
            // A write with no data empties the clipboard.
            try protocol.kittyWrite(w, o.selection, mime, data);
        } else {
            var one: Io.Writer.Allocating = .init(ctx.gpa);
            defer one.deinit();
            // OSC 52 with nothing in it is not a clear everywhere.
            if (action == .clear or data.len == 0)
                try protocol.osc52Clear(&one.writer, o.selection)
            else
                try protocol.osc52Write(&one.writer, o.selection, data);
            try w.writeAll(one.written());
            // tmux takes the plain form when set-clipboard is on, and passes
            // the wrapped one outwards when allow-passthrough is on.
            if (hints.multiplexer == .tmux) try passthrough.write(w, .tmux, one.written());
        },
        .paste => if (kitty) try protocol.kittyRead(w, o.selection, mime) else try protocol.osc52Query(w, o.selection),
        .types => try protocol.kittyRead(w, o.selection, "."),
    }
    try session.write(request.written());
    // OSC 52 writes are not answered.
    if ((action == .copy or action == .clear) and !kitty) return 0;

    var replies: std.ArrayList(u8) = .empty;
    defer replies.deinit(ctx.gpa);
    var buf: [8192]u8 = undefined;
    var scanned: usize = 0;
    while (true) {
        const n = try session.read(&buf, o.timeout_ms);
        if (n == 0) {
            if (action == .copy or action == .clear)
                safe_text.warn(ctx, "the terminal did not answer; it may not support the Kitty clipboard protocol", .{})
            else
                safe_text.warn(ctx, "the terminal did not answer; it may not allow reading the clipboard", .{});
            return 5;
        }
        if (replies.items.len + n > max_data / 3 * 5) return error.BadReply;
        try replies.appendSlice(ctx.gpa, buf[0..n]);
        // Look for the end of a sequence only in what is new, so that a large
        // paste is not scanned over and over.
        const from = scanned -| 1;
        if (std.mem.indexOfAnyPos(u8, replies.items, from, "\x07\\") == null) {
            scanned = replies.items.len;
            continue;
        }
        var used: usize = 0;
        while (protocol.nextOsc(replies.items[used..])) |osc| {
            used += osc.end;
            switch (try protocol.take(ctx.gpa, osc.body, got)) {
                .done => return 0,
                .failed => |word| {
                    var safe: [20]u8 = undefined;
                    const shown = safe[0..@min(word.len, safe.len)];
                    for (shown, word[0..shown.len]) |*d, c| d.* = if (std.ascii.isAlphanumeric(c)) c else '?';
                    safe_text.warn(ctx, "the terminal refused: {s}", .{shown});
                    return 1;
                },
                else => {},
            }
        }
        replies.replaceRangeAssumeCapacity(0, used, &.{});
        scanned = replies.items.len;
    }
}

fn print(ctx: cli.Context, action: Action, data: []const u8) u8 {
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    const on_terminal = Io.File.stdout().isTty(ctx.io) catch true;
    const written = if (action == .types) writeTypes(w, data) else if (on_terminal) writeSafe(w, data) else w.writeAll(data);
    written catch return 4;
    w.flush() catch return 4;
    return 0;
}

/// The types arrive separated by spaces; one is written per line.
fn writeTypes(w: *Io.Writer, data: []const u8) Io.Writer.Error!void {
    var it = std.mem.tokenizeAny(u8, data, " \n");
    while (it.next()) |t| {
        try writeSafe(w, t);
        try w.writeByte('\n');
    }
}

/// Text with the controls that could act on a terminal replaced by '?'.
fn writeSafe(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const code: ?u21 = if (n == 0 or i + n > text.len) null else std.unicode.utf8Decode(text[i..][0..n]) catch null;
        const c = code orelse {
            try w.writeByte('?');
            i += 1;
            continue;
        };
        const control = (c < 0x20 and c != '\n' and c != '\t') or (c >= 0x7f and c < 0xa0);
        if (control) try w.writeByte('?') else try w.writeAll(text[i..][0..n]);
        i += n;
    }
}

test "pasted text cannot act on a terminal" {
    var buf: [100]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeSafe(&w, "a\x1b[2J\tb\r\n\u{9b}é\xff");
    try std.testing.expectEqualStrings("a?[2J\tb?\n?é?", w.buffered());
}

test "help text names every option" {
    inline for (.{ "--primary", "--trim-newline", "--type", "--protocol", "--timeout" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}
