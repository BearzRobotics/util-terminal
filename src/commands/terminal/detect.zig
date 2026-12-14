// SPDX-License-Identifier: GPL-2.0-or-later
//! detect: report which terminal capabilities are supported, verified,
//! unsupported or unknown. Thin frontend over `terminal/detection`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const json = core.json;
const lib_caps = @import("../../terminal/capabilities.zig");
const lib_detect = @import("../../terminal/detection/detect.zig");
const root = @import("../../root.zig");
const writeSafe = root.media.document.text.writeSafe;

const Format = enum { text, json };

const help_text =
    \\Usage: detect [OPTION]...
    \\Probe the controlling terminal and report its capabilities.
    \\
    \\Each capability is one of: verified (an active probe worked), supported
    \\(the terminal advertised it), unsupported, or unknown. Environment
    \\variables are shown as hints and never change a result.
    \\
    \\  -j, --json          write the result as one JSON object
    \\  -t, --timeout=MS    wait at most MS milliseconds of silence for replies
    \\                        (1-60000, default 500)
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 on success, 1 if the terminal did not answer, 2 for usage
    \\errors, 4 if no terminal could be opened or read.
    \\
    \\Examples:
    \\  detect
    \\  detect --json --timeout=2000 | jq .graphics
    \\  if detect --json | grep -q '"kitty":"verified"'; then echo kitty; fi
    \\
    \\See detect(1) in the manual (man detect).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var format: Format = .text;
    var timeout_ms: i32 = 500;

    var p = getopt.Parser.init(ctx, "hjt:", &.{
        .{ .name = "json", .id = 'j' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "detect (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'j' => format = .json,
            't' => {
                const ms = std.fmt.parseInt(i32, o.arg.?, 10) catch 0;
                if (ms < 1 or ms > 60000) {
                    getopt.usageError(ctx, "invalid timeout: '{s}'", .{o.arg.?});
                    return 2;
                }
                timeout_ms = ms;
            },
            else => unreachable,
        },
    };
    if (p.operands.items.len != 0) {
        getopt.usageError(ctx, "extra operand '{s}'", .{p.operands.items[0]});
        return 2;
    }

    const hints = lib_caps.Hints.fromEnv(ctx, cli.getenv);
    const result = lib_detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms }) catch |e| {
        switch (e) {
            error.Interrupted => return 130,
            error.NoTerminal => safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{}),
            error.Unsupported => safe_text.warn(ctx, "terminal detection is not supported on this platform", .{}),
            error.ReadFailed, error.WriteFailed => safe_text.warn(ctx, "terminal I/O failed", .{}),
        }
        return 4;
    };

    const be = Backends.find(ctx);
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    const written = switch (format) {
        .text => renderTextWith(w, &result, be),
        .json => renderJsonWith(w, &result, be),
    };
    written catch return 1;
    w.flush() catch return 1;

    if (!result.answered) {
        safe_text.warn(ctx, "the terminal did not answer within {d} ms; results are unknown", .{timeout_ms});
        return 1;
    }
    return 0;
}

fn row(w: *Io.Writer, name: []const u8, status: lib_caps.Status) Io.Writer.Error!void {
    try w.print("  {s:<24}{s}\n", .{ name, @tagName(status) });
}

/// Optional external programs the media commands can use (decision 0007).
pub const Backends = struct {
    ffmpeg: bool = false,
    ffprobe: bool = false,
    mpv: bool = false,

    fn onPath(ctx: cli.Context, name: []const u8) bool {
        const path = cli.getenv(ctx, "PATH") orelse return false;
        var it = std.mem.splitScalar(u8, path, ':');
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        while (it.next()) |dir| {
            if (dir.len == 0 or dir[0] != '/') continue;
            const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
            Io.Dir.cwd().access(ctx.io, full, .{ .execute = true }) catch continue;
            return true;
        }
        return false;
    }

    pub fn find(ctx: cli.Context) Backends {
        return .{ .ffmpeg = onPath(ctx, "ffmpeg"), .ffprobe = onPath(ctx, "ffprobe"), .mpv = onPath(ctx, "mpv") };
    }
};

fn found(b: bool) []const u8 {
    return if (b) "found" else "not found";
}

pub fn renderText(w: *Io.Writer, c: *const lib_caps.Capabilities) Io.Writer.Error!void {
    return renderTextWith(w, c, .{});
}

pub fn renderTextWith(w: *Io.Writer, c: *const lib_caps.Capabilities, be: Backends) Io.Writer.Error!void {
    try w.writeAll("terminal:  ");
    if (c.version()) |v| try writeSafe(w, v) else try w.writeAll("(no XTVERSION reply)");
    try w.writeAll("\n\nhints (environment, not evidence):\n");
    try w.writeAll("  TERM                    ");
    try writeSafe(w, c.hints.term orelse "(unset)");
    try w.writeAll("\n  TERM_PROGRAM            ");
    try writeSafe(w, c.hints.term_program orelse "(unset)");
    try w.writeAll("\n  COLORTERM               ");
    try writeSafe(w, c.hints.colorterm orelse "(unset)");
    try w.print("\n  multiplexer             {s}\n  ssh                     {s}\n", .{ @tagName(c.hints.multiplexer), if (c.hints.ssh) "yes" else "no" });
    if (c.hints.multiplexer != .none)
        try w.writeAll("  note: replies come from the multiplexer, not necessarily the outer terminal\n");

    try w.writeAll("\ngraphics:\n");
    try row(w, "kitty", c.graphics.kitty);
    try row(w, "kitty png (f=100)", c.graphics.kitty_png);
    try row(w, "sixel", c.graphics.sixel);
    try row(w, "iterm2", c.graphics.iterm2);
    try w.writeAll("\nkeyboard:\n");
    try row(w, "kitty", c.keyboard.kitty);
    try w.writeAll("\nmodes:\n");
    try row(w, "bracketed-paste (2004)", c.modes.bracketed_paste);
    try row(w, "focus-events (1004)", c.modes.focus_events);
    try row(w, "sgr-mouse (1006)", c.modes.sgr_mouse);
    try row(w, "sync-output (2026)", c.modes.synchronized_output);
    try row(w, "grapheme-cluster (2027)", c.modes.grapheme_clustering);
    try w.writeAll("\nbackends (optional programs on PATH):\n");
    try w.print("  {s:<24}{s}\n  {s:<24}{s}\n  {s:<24}{s}\n", .{ "ffmpeg", found(be.ffmpeg), "ffprobe", found(be.ffprobe), "mpv", found(be.mpv) });
}

pub fn renderJson(w: *Io.Writer, c: *const lib_caps.Capabilities) Io.Writer.Error!void {
    return renderJsonWith(w, c, .{});
}

pub fn renderJsonWith(w: *Io.Writer, c: *const lib_caps.Capabilities, be: Backends) Io.Writer.Error!void {
    try w.writeAll("{\"answered\":");
    try w.writeAll(if (c.answered) "true" else "false");
    try w.writeAll(",\"version\":");
    try json.writeOptString(w, c.version());
    try w.writeAll(",\"hints\":{\"term\":");
    try json.writeOptString(w, c.hints.term);
    try w.writeAll(",\"term_program\":");
    try json.writeOptString(w, c.hints.term_program);
    try w.writeAll(",\"colorterm\":");
    try json.writeOptString(w, c.hints.colorterm);
    try w.print(",\"multiplexer\":\"{s}\",\"ssh\":{s}}}", .{ @tagName(c.hints.multiplexer), if (c.hints.ssh) "true" else "false" });
    try w.print(",\"graphics\":{{\"kitty\":\"{s}\",\"kitty_png\":\"{s}\",\"sixel\":\"{s}\",\"iterm2\":\"{s}\"}}", .{ @tagName(c.graphics.kitty), @tagName(c.graphics.kitty_png), @tagName(c.graphics.sixel), @tagName(c.graphics.iterm2) });
    try w.print(",\"keyboard\":{{\"kitty\":\"{s}\",\"kitty_flags\":{d}}}", .{ @tagName(c.keyboard.kitty), c.keyboard.kitty_flags });
    try w.print(",\"modes\":{{\"bracketed_paste\":\"{s}\",\"focus_events\":\"{s}\",\"sgr_mouse\":\"{s}\",\"synchronized_output\":\"{s}\",\"grapheme_clustering\":\"{s}\"}}", .{
        @tagName(c.modes.bracketed_paste),     @tagName(c.modes.focus_events),        @tagName(c.modes.sgr_mouse),
        @tagName(c.modes.synchronized_output), @tagName(c.modes.grapheme_clustering),
    });
    try w.print(",\"backends\":{{\"ffmpeg\":{s},\"ffprobe\":{s},\"mpv\":{s}}}}}\n", .{
        if (be.ffmpeg) "true" else "false", if (be.ffprobe) "true" else "false", if (be.mpv) "true" else "false",
    });
}

test "text output neutralises control bytes from the terminal" {
    const t = std.testing;
    var c: lib_caps.Capabilities = .{};
    c.setVersion("evil\x1b]0;pwned\x07");
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try renderText(&aw.writer, &c);
    try t.expect(std.mem.indexOfScalar(u8, aw.written(), 0x1b) == null);
    try t.expect(std.mem.indexOf(u8, aw.written(), "evil?]0;pwned?") != null);
}

test "json output escapes and is well formed" {
    const t = std.testing;
    var c: lib_caps.Capabilities = .{ .answered = true };
    c.setVersion("a\"b\x1b");
    c.graphics.kitty = .verified;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try renderJson(&aw.writer, &c);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, aw.written(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try t.expectEqualStrings("a\"b\x1b", obj.get("version").?.string);
    try t.expectEqualStrings("verified", obj.get("graphics").?.object.get("kitty").?.string);
    try t.expect(obj.get("answered").?.bool);
}
