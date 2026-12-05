// SPDX-License-Identifier: GPL-2.0-or-later
//! test: exercise terminal features and report what actually works.
//! Thin frontend over `terminal/verify`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const caps = @import("../../terminal/capabilities.zig");
const detect = @import("../../terminal/detection/detect.zig");
const kitty_checks = @import("../../terminal/verify/kitty_graphics.zig");
const keyboard_checks = @import("../../terminal/verify/keyboard.zig");
const Session = @import("../../terminal/session.zig").Session;
const SessionError = @import("../../terminal/session.zig").Error;
const root = @import("../../root.zig");

const help_text =
    \\Usage: test [OPTION]... [graphics]
    \\Exercise terminal features and report whether each one works.
    \\
    \\Unlike detect, which asks what the terminal claims to support, test makes
    \\the terminal do the work and reads its reply. Nothing visible is drawn and
    \\whatever was created is deleted again.
    \\
    \\  graphics            Kitty graphics protocol features
    \\  keyboard            Kitty keyboard protocol and input modes
    \\
    \\With no group, every group runs.
    \\
    \\  -t, --timeout=MS    wait at most MS milliseconds of silence for a reply
    \\                        (1-60000, default 500)
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 if every check passed, 1 if any check failed or got no
    \\reply, 2 for usage errors, 4 if no terminal could be opened or read.
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var timeout_ms: i32 = 500;

    var p = getopt.Parser.init(ctx, "t:", &.{
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "test (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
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
    const operands = p.operands.items;
    if (operands.len > 1) {
        getopt.usageError(ctx, "extra operand '{s}'", .{operands[1]});
        return 2;
    }
    var want_graphics = true;
    var want_keyboard = true;
    if (operands.len == 1) {
        want_graphics = std.mem.eql(u8, operands[0], "graphics");
        want_keyboard = std.mem.eql(u8, operands[0], "keyboard");
        if (!want_graphics and !want_keyboard) {
            getopt.usageError(ctx, "unknown test group '{s}' (known: graphics, keyboard)", .{operands[0]});
            return 2;
        }
    }

    const hints = caps.Hints.fromEnv(ctx, cli.getenv);
    var session = Session.open(ctx.io) catch |e| {
        switch (e) {
            error.Unsupported => cli.warn(ctx, "terminal tests are not supported on this platform", .{}),
            else => cli.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{}),
        }
        return 4;
    };
    // Results are collected while the terminal is in raw mode and printed
    // after it is restored, so output never mixes with the terminal's replies.
    var report: [4096]u8 = undefined;
    var rw = Io.Writer.fixed(&report);
    const status = runGroups(&session, hints, timeout_ms, &rw, want_graphics, want_keyboard);
    session.close();
    const result = status catch {
        cli.warn(ctx, "terminal I/O failed", .{});
        return 4;
    };
    if (result == .interrupted) return 130;
    if (!cli.writeStdout(ctx.io, rw.buffered())) return 1;
    return if (result == .all_passed) 0 else 1;
}

const Status = enum { all_passed, some_failed, interrupted };

fn runGroups(session: *Session, hints: caps.Hints, timeout_ms: i32, out: *Io.Writer, graphics: bool, keyboard: bool) SessionError!Status {
    var all = true;
    if (graphics) switch (try runGraphics(session, hints, timeout_ms, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (keyboard) switch (try runKeyboard(session, timeout_ms, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    return if (all) .all_passed else .some_failed;
}

/// Run the keyboard and input-mode checks, appending one line per check.
fn runKeyboard(session: *Session, timeout_ms: i32, out: *Io.Writer) SessionError!Status {
    var buf: [1024]u8 = undefined;
    var all = true;
    const Check = struct { name: []const u8, result: kitty_checks.Result };
    const checks = [_]Check{
        .{ .name = "kitty keyboard flags push/pop", .result = keyboard_checks.kittyKeyboardPushPop(session, timeout_ms, &buf) catch |e| return keyError(e) },
        .{ .name = "bracketed paste (2004) set/reset", .result = keyboard_checks.modeSetReset(session, timeout_ms, &buf, 2004) catch |e| return keyError(e) },
        .{ .name = "focus events (1004) set/reset", .result = keyboard_checks.modeSetReset(session, timeout_ms, &buf, 1004) catch |e| return keyError(e) },
    };
    for (checks) |c| {
        line(out, c.name, c.result) catch return error.WriteFailed;
        if (c.result.outcome != .pass) all = false;
    }
    return if (all) .all_passed else .some_failed;
}

fn keyError(e: SessionError) SessionError!Status {
    return if (e == error.Interrupted) .interrupted else e;
}

/// Run the Kitty graphics checks, appending one line per check to `out`.
fn runGraphics(session: *Session, hints: caps.Hints, timeout_ms: i32, out: *Io.Writer) SessionError!Status {
    const o: kitty_checks.Options = .{ .mode = detect.passthroughFor(hints), .idle_timeout_ms = timeout_ms };
    var reply_buf: [1024]u8 = undefined;
    var all = true;

    const r = kitty_checks.transmit(session, o, &reply_buf) catch |e| switch (e) {
        error.Interrupted => return .interrupted,
        else => |other| return other,
    };
    line(out, "kitty transmit (a=t, PNG)", r) catch return error.WriteFailed;
    const stored = r.outcome == .pass;
    if (!stored) all = false;

    // Control: an unknown image must be rejected, or the delete check below
    // would pass on a terminal that answers OK to everything.
    const control = kitty_checks.placeUnknown(session, o, &reply_buf) catch |e| switch (e) {
        error.Interrupted => return .interrupted,
        else => |other| return other,
    };
    line(out, "kitty rejects an unknown image id (control)", control) catch return error.WriteFailed;
    if (control.outcome != .pass) all = false;

    // Checks that need the stored image. Deletion goes last: it removes it.
    const Dependent = struct { name: []const u8, run: *const fn (*Session, kitty_checks.Options, []u8) SessionError!kitty_checks.Result };
    const dependent = [_]Dependent{
        .{ .name = "kitty placement (a=p, 1x1 cells)", .run = &kitty_checks.place },
        .{ .name = "kitty placement with crop (x,y,w,h)", .run = &kitty_checks.placeCropped },
        .{ .name = "kitty two images at once, delete one", .run = &kitty_checks.multipleImages },
        .{ .name = "kitty delete by id (a=d,d=I)", .run = &kitty_checks.deleteThenPlace },
    };
    for (dependent) |d| {
        const dr: kitty_checks.Result = if (stored) d.run(session, o, &reply_buf) catch |e| switch (e) {
            error.Interrupted => return .interrupted,
            else => |other| return other,
        } else .{ .outcome = .skipped };
        line(out, d.name, dr) catch return error.WriteFailed;
        if (dr.outcome != .pass) all = false;
    }

    kitty_checks.deleteCheckImage(session, o) catch |e| switch (e) {
        error.Interrupted => return .interrupted,
        else => |other| return other,
    };
    return if (all) .all_passed else .some_failed;
}

fn line(w: *Io.Writer, name: []const u8, r: kitty_checks.Result) error{WriteFailed}!void {
    const label = switch (r.outcome) {
        .pass => "PASS",
        .fail => "FAIL",
        .no_reply => "NONE",
        .skipped => "SKIP",
    };
    w.print("{s}  {s}", .{ label, name }) catch return error.WriteFailed;
    if (r.outcome == .fail) {
        w.writeAll(": ") catch return error.WriteFailed;
        for (r.message) |b| w.writeByte(if (b < 0x20 or b == 0x7f) '?' else b) catch return error.WriteFailed;
    } else if (r.outcome == .skipped) {
        w.writeAll(": needs the transmission check to pass") catch return error.WriteFailed;
    } else if (r.outcome == .no_reply) {
        w.writeAll(": the terminal did not reply") catch return error.WriteFailed;
    }
    w.writeByte('\n') catch return error.WriteFailed;
}

test "line formats each outcome and sanitises the terminal's message" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try line(&w, "x", .{ .outcome = .pass, .message = "OK" });
    try line(&w, "y", .{ .outcome = .fail, .message = "E\x1b[2JBAD" });
    try line(&w, "z", .{ .outcome = .no_reply });
    try line(&w, "s", .{ .outcome = .skipped });
    try t.expectEqualStrings("PASS  x\nFAIL  y: E?[2JBAD\nNONE  z: the terminal did not reply\nSKIP  s: needs the transmission check to pass\n", w.buffered());
}
