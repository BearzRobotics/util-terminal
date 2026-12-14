// SPDX-License-Identifier: GPL-2.0-or-later
//! test: exercise terminal features and report what actually works.
//! Thin frontend over `terminal/verify`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const caps = @import("../../terminal/capabilities.zig");
const detect = @import("../../terminal/detection/detect.zig");
const kitty_checks = @import("../../terminal/verify/kitty_graphics.zig");
const keyboard_checks = @import("../../terminal/verify/keyboard.zig");
const visual_checks = @import("../../terminal/verify/visual.zig");
const bench = @import("../../terminal/verify/bench.zig");
const screen_checks = @import("../../terminal/verify/screen.zig");
const style_checks = @import("../../terminal/verify/style.zig");
const input_events = @import("../../terminal/verify/input.zig");
const Session = @import("../../terminal/session.zig").Session;
const SessionError = @import("../../terminal/session.zig").Error;
const root = @import("../../root.zig");
const transfer = @import("../../terminal/transfer.zig");

/// Printed after the usage line, which names the program as it was run.
const help_text =
    \\Exercise terminal features and report whether each one works.
    \\
    \\Unlike detect, which asks what the terminal claims to support, test makes
    \\the terminal do the work and reads its reply. Nothing visible is drawn and
    \\whatever was created is deleted again.
    \\
    \\  graphics            Kitty graphics protocol features
    \\  keyboard            Kitty keyboard protocol and input modes
    \\  mouse               mouse reporting modes (1000, 1002, 1003, 1006)
    \\  screen              cursor movement, tabs, wrapping, scroll regions,
    \\                        alternate screen (checked by asking for the cursor)
    \\  charset             how many cells characters take (wide, combining, emoji)
    \\  visual              draws pictures and asks you whether they look right
    \\  colors              asks which colours the terminal registers, then shows
    \\                        sample sheets for you to confirm
    \\  text                the same for bold, italic, underlines and the rest
    \\  input               shows each key, mouse and focus event as it arrives,
    \\                        until q or Ctrl-C (or a minute without input)
    \\  bench               sends raw video-style frames at four sizes and reports
    \\                        how many frames per second the terminal takes
    \\
    \\Several groups may be named; each runs once and all share one report.
    \\With no group, graphics, keyboard, mouse, screen and charset run; the
    \\others draw or need a person, so they only run when named.
    \\
    \\  -j, --json          write a JSON array of {"name","result","message"}
    \\  -t, --timeout=MS    wait at most MS milliseconds of silence for a reply
    \\                        (1-60000, default 500)
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 if every check passed, 1 if any check failed or got no
    \\reply, 2 for usage errors, 4 if no terminal could be opened or read.
    \\
    \\Examples:
    \\  test graphics
    \\  util-terminal test -j graphics keyboard mouse
    \\
    \\See test(1) in the manual (man test).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var timeout_ms: i32 = 500;
    var as_json = false;

    var p = getopt.Parser.init(ctx, "hjt:", &.{
        .{ .name = "json", .id = 'j' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, "Usage: ") and cli.writeStdout(ctx.io, ctx.name) and
                cli.writeStdout(ctx.io, " [OPTION]... [GROUP]...\n") and cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, ctx.name) and cli.writeStdout(ctx.io, " (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'j' => as_json = true,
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
    var groups: Groups = .{};
    for (p.operands.items) |operand| {
        if (!groups.add(operand)) {
            getopt.usageError(ctx, "unknown test group '{s}' (known: graphics, keyboard, mouse, screen, charset, visual, colors, text, input, bench)", .{operand});
            return 2;
        }
    }
    if (p.operands.items.len == 0) groups = Groups.default;

    const hints = caps.Hints.fromEnv(ctx, cli.getenv);
    var session = Session.open(ctx.io) catch |e| {
        switch (e) {
            error.Unsupported => safe_text.warn(ctx, "terminal tests are not supported on this platform", .{}),
            else => safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{}),
        }
        return 4;
    };
    // Results are collected while the terminal is in raw mode and printed
    // after it is restored, so output never mixes with the terminal's replies.
    var report: [16384]u8 = undefined;
    var rw = Io.Writer.fixed(&report);
    var rep: Report = .{ .w = &rw, .json = as_json };
    if (as_json) rw.writeByte('[') catch return 1;
    const status = runGroups(ctx.gpa, &session, hints, timeout_ms, &rep, groups);
    session.close();
    const result = status catch {
        safe_text.warn(ctx, "terminal I/O failed", .{});
        return 4;
    };
    if (result == .interrupted) return 130;
    if (as_json) rw.writeAll("]\n") catch return 1;
    if (!cli.writeStdout(ctx.io, rw.buffered())) return 1;
    return if (result == .all_passed) 0 else 1;
}

const Status = enum { all_passed, some_failed, interrupted };

/// The test groups to run. They run in the order of the fields.
const Groups = struct {
    graphics: bool = false,
    keyboard: bool = false,
    mouse: bool = false,
    screen: bool = false,
    charset: bool = false,
    visual: bool = false,
    colors: bool = false,
    text: bool = false,
    input: bool = false,
    bench: bool = false,

    const default: Groups = .{ .graphics = true, .keyboard = true, .mouse = true, .screen = true, .charset = true };

    /// Select the group called `name`; false if there is none.
    fn add(g: *Groups, name: []const u8) bool {
        inline for (.{ "graphics", "keyboard", "mouse", "screen", "charset", "visual", "colors", "text", "input", "bench" }) |known| {
            if (std.mem.eql(u8, name, known)) {
                @field(g, known) = true;
                return true;
            }
        }
        return false;
    }
};

fn runGroups(gpa: std.mem.Allocator, session: *Session, hints: caps.Hints, timeout_ms: i32, out: *Report, g: Groups) SessionError!Status {
    var all = true;
    if (g.graphics) switch (try runGraphics(gpa, session, hints, timeout_ms, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.keyboard) switch (try runKeyboard(session, timeout_ms, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.mouse) switch (try runMouse(session, timeout_ms, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.screen or g.charset) switch (try runScreen(session, timeout_ms, out, g.screen, g.charset)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.visual) switch (try runVisual(session, hints, timeout_ms, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.colors) switch (try runStyle(session, timeout_ms, out, &style_checks.colour_attributes, "colour: sample sheet", &style_checks.colourSheet)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.text) switch (try runStyle(session, timeout_ms, out, &style_checks.text_attributes, "style: sample sheet", &style_checks.textSheet)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.input) switch (try runInput(session, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    if (g.bench) switch (try runBench(gpa, session, hints, timeout_ms, out)) {
        .all_passed => {},
        .some_failed => all = false,
        .interrupted => return .interrupted,
    };
    return if (all) .all_passed else .some_failed;
}

/// Screen and character-width checks, each answered by a cursor position report.
fn runScreen(session: *Session, timeout_ms: i32, out: *Report, screen: bool, charset: bool) SessionError!Status {
    const o: screen_checks.Options = .{ .idle_timeout_ms = timeout_ms };
    var buf: [1024]u8 = undefined;
    var scratch: [128]u8 = undefined;
    var all = true;
    if (screen) {
        const r = screen_checks.alternateScreenKeepsCursor(session, o, &buf, &scratch) catch |e| return keyError(e);
        out.add("screen: the alternate screen gives the cursor back (1049)", r) catch return error.WriteFailed;
        if (r.outcome != .pass) all = false;
    }
    screen_checks.enter(session) catch |e| return keyError(e);
    defer screen_checks.leave(session) catch {};
    if (screen) {
        for (screen_checks.checks) |c| {
            const r = screen_checks.run(session, o, &buf, &scratch, c) catch |e| return keyError(e);
            out.add(c.name, r) catch return error.WriteFailed;
            if (r.outcome != .pass) all = false;
        }
        const Special = struct { name: []const u8, run: *const fn (*Session, screen_checks.Options, []u8, []u8) SessionError!kitty_checks.Result };
        const special = [_]Special{
            .{ .name = "screen: autowrap holds the last column, then wraps (DECAWM on)", .run = &screen_checks.autowrap },
            .{ .name = "screen: no wrap with autowrap off (DECAWM off)", .run = &screen_checks.noAutowrap },
        };
        for (special) |sp| {
            const r = sp.run(session, o, &buf, &scratch) catch |e| return keyError(e);
            out.add(sp.name, r) catch return error.WriteFailed;
            if (r.outcome != .pass) all = false;
        }
    }
    if (charset) {
        for (screen_checks.widths) |w| {
            const r = screen_checks.runWidth(session, o, &buf, &scratch, w) catch |e| return keyError(e);
            out.add(w.name, r) catch return error.WriteFailed;
            if (r.outcome != .pass) all = false;
        }
    }
    return if (all) .all_passed else .some_failed;
}

/// Frame throughput: the round trip alone, raw frames at several sizes, PNG
/// frames, and a paced run. One line each.
fn runBench(gpa: std.mem.Allocator, session: *Session, hints: caps.Hints, timeout_ms: i32, out: *Report) SessionError!Status {
    const o: kitty_checks.Options = .{ .mode = detect.passthroughFor(hints), .idle_timeout_ms = timeout_ms };
    if (o.mode != .none) {
        out.add("bench: raw frames", .{ .outcome = .skipped, .message = "not meaningful through a multiplexer" }) catch return error.WriteFailed;
        return .all_passed;
    }
    var buf: [1024]u8 = undefined;
    var name_buf: [220]u8 = undefined;
    var all = true;
    if (bench.slow_build)
        out.add("bench: this is a Debug build, so the encoding times below are inflated (the terminal times are not); build with -Doptimize=ReleaseFast for fair encoding numbers", .{ .outcome = .skipped, .message = "note" }) catch return error.WriteFailed;

    // A terminal that answers the question but ignores the pictures would
    // "take" every frame: it must show that it takes a picture before any
    // frame is timed.
    const takes = kitty_checks.transmit(session, o, &buf) catch |e| return keyError(e);
    kitty_checks.deleteCheckImage(session, o) catch {};
    if (takes.outcome != .pass) {
        out.add("bench: the terminal takes a Kitty picture", .{ .outcome = if (takes.outcome == .fail) .fail else .no_reply, .message = if (takes.message.len > 0) takes.message else "no answer to a picture, so no frame is timed" }) catch return error.WriteFailed;
        return .some_failed;
    }

    var mean: f64 = 0;
    var worst: f64 = 0;
    bench.useRunId(session.io);
    bench.roundTrip(session, o, &buf, &mean, &worst) catch |e| return keyError(e);
    const rt_name = std.fmt.bufPrint(&name_buf, "bench round trip of the question alone: mean {d:.2} ms, worst {d:.2} ms (the least any frame can cost)", .{ mean, worst }) catch "bench round trip";
    out.add(rt_name, .{ .outcome = .pass }) catch return error.WriteFailed;

    const Step = struct { case: bench.Case, format: bench.Format };
    var steps: [bench.cases.len + 3]Step = undefined;
    for (bench.cases, 0..) |c, i| steps[i] = .{ .case = c, .format = .raw };
    steps[bench.cases.len] = .{ .case = bench.mid_case, .format = .png };
    steps[bench.cases.len + 1] = .{ .case = bench.mid_case, .format = .rgb };
    steps[bench.cases.len + 2] = .{ .case = bench.mid_case, .format = .shm };
    const shared = (transfer.querySharedMemory(session, o) catch |e| return keyError(e)).outcome == .pass;
    for (steps) |st| {
        if (st.format == .shm and !shared) {
            out.add("bench: shared memory frames", .{ .outcome = .skipped, .message = "the terminal does not read shared memory" }) catch return error.WriteFailed;
            continue;
        }
        var stats: bench.Stats = .{};
        const r = bench.run(session, gpa, o, st.case, st.format, &buf, &stats) catch |e| switch (e) {
            error.OutOfMemory => kitty_checks.Result{ .outcome = .fail, .message = "out of memory" },
            else => |se| {
                bench.cleanup(session, o) catch {};
                return keyError(se);
            },
        };
        const kind = st.format.label();
        const name = if (r.outcome == .pass)
            std.fmt.bufPrint(&name_buf, "bench {d}x{d} {s} ({d} KiB/frame): {d:.1} frames/s; terminal {d:.1} ms/frame = {d:.1} MiB/s (worst {d:.1} ms); encoding {d:.1} ms; {d} frames", .{ st.case.width, st.case.height, kind, stats.frame_bytes / 1024, stats.fps(), stats.ack_ms, stats.mibPerSecond(), stats.worst_ack_ms, stats.encode_ms, stats.frames }) catch "bench"
        else
            std.fmt.bufPrint(&name_buf, "bench {d}x{d} {s}", .{ st.case.width, st.case.height, kind }) catch "bench";
        out.add(name, r) catch return error.WriteFailed;
        if (r.outcome != .pass) all = false;
    }

    const rates = [_]u32{ 15, 30 };
    for (rates) |rate| {
        var stats: bench.Stats = .{};
        const r = bench.paced(session, gpa, o, bench.mid_case, rate, 3, &buf, &stats) catch |e| switch (e) {
            error.OutOfMemory => kitty_checks.Result{ .outcome = .fail, .message = "out of memory" },
            else => |se| {
                bench.cleanup(session, o) catch {};
                return keyError(se);
            },
        };
        const name = if (r.outcome == .pass)
            std.fmt.bufPrint(&name_buf, "bench paced {d}x{d} raw at {d} frames/s for 3 s: {d} shown, {d} dropped, worst frame {d:.1} ms (a frame must take under {d:.1} ms to keep up)", .{ bench.mid_case.width, bench.mid_case.height, rate, stats.frames, stats.dropped, stats.worst_ack_ms, 1000.0 / @as(f64, @floatFromInt(rate)) }) catch "bench paced"
        else
            std.fmt.bufPrint(&name_buf, "bench paced at {d} frames/s", .{rate}) catch "bench paced";
        out.add(name, r) catch return error.WriteFailed;
        if (r.outcome != .pass) all = false;
    }
    bench.cleanup(session, o) catch |e| return keyError(e);
    return if (all) .all_passed else .some_failed;
}

/// Run the checks a person confirms by eye. Each draws a labelled picture and
/// asks; the stored check image is deleted at the end.
fn runVisual(session: *Session, hints: caps.Hints, timeout_ms: i32, out: *Report) SessionError!Status {
    const o: kitty_checks.Options = .{ .mode = detect.passthroughFor(hints), .idle_timeout_ms = timeout_ms };
    var buf: [1024]u8 = undefined;
    var all = true;
    const stored = kitty_checks.transmit(session, o, &buf) catch |e| return keyError(e);
    if (stored.outcome != .pass) {
        out.add("visual: terminal stores the check image", stored) catch return error.WriteFailed;
        return .some_failed;
    }
    const Check = struct { name: []const u8, run: *const fn (*Session, kitty_checks.Options, []u8) SessionError!kitty_checks.Result };
    const checks = [_]Check{
        .{ .name = "visual: four coloured blocks", .run = &visual_checks.colours },
        .{ .name = "visual: crop shows one red block", .run = &visual_checks.cropped },
        .{ .name = "visual: delete removes the picture", .run = &visual_checks.deleted },
    };
    for (checks) |c| {
        const r = c.run(session, o, &buf) catch |e| return keyError(e);
        out.add(c.name, r) catch return error.WriteFailed;
        if (r.outcome != .pass) all = false;
    }
    kitty_checks.deleteCheckImage(session, o) catch |e| return keyError(e);
    return if (all) .all_passed else .some_failed;
}

/// The attributes the terminal registers, then the sheet a person judges.
fn runStyle(session: *Session, timeout_ms: i32, out: *Report, attributes: []const style_checks.Attribute, sheet_name: []const u8, sheet: *const fn (*Session) SessionError!kitty_checks.Result) SessionError!Status {
    var all = true;
    for (attributes) |a| {
        const r = style_checks.registers(session, timeout_ms, a) catch |e| return keyError(e);
        out.add(a.name, r) catch return error.WriteFailed;
        if (r.outcome == .fail or r.outcome == .no_reply) all = false;
    }
    const r = sheet(session) catch |e| return keyError(e);
    out.add(sheet_name, r) catch return error.WriteFailed;
    if (r.outcome == .fail or r.outcome == .no_reply) all = false;
    return if (all) .all_passed else .some_failed;
}

/// Show events as they come. Ctrl-C is how to leave, so it is not an
/// interruption of the whole run.
fn runInput(session: *Session, out: *Report) SessionError!Status {
    session.write("\r\nPress keys, use the mouse, change windows, paste. q or Ctrl-C ends.\r\n" ++ input_events.enable) catch |e| return keyError(e);
    defer session.write(input_events.disable) catch {};
    var buf: [4096]u8 = undefined;
    var count: usize = 0;
    reading: while (true) {
        const n = session.read(&buf, 60_000) catch |e| switch (e) {
            error.Interrupted => break,
            else => return e,
        };
        if (n == 0) break;
        var rest: []const u8 = buf[0..n];
        while (rest.len > 0) {
            const event = rest[0..input_events.length(rest)];
            rest = rest[event.len..];
            if (input_events.quits(event)) break :reading;
            var line_buf: [512]u8 = undefined;
            var w: Io.Writer = .fixed(&line_buf);
            showEvent(&w, event) catch {};
            session.write(w.buffered()) catch |e| return keyError(e);
            count += 1;
        }
    }
    var name: [64]u8 = undefined;
    out.add(std.fmt.bufPrint(&name, "input: {d} events shown", .{count}) catch "input", .{ .outcome = .pass }) catch return error.WriteFailed;
    return .all_passed;
}

fn showEvent(w: *Io.Writer, event: []const u8) Io.Writer.Error!void {
    var bytes: [64]u8 = undefined;
    var b: Io.Writer = .fixed(&bytes);
    // A long sequence is cut short here; the words still say what it was.
    input_events.writeBytes(&b, event) catch {};
    try w.print("  {s: <24} ", .{b.buffered()});
    try input_events.describe(w, event);
    try w.writeAll("\r\n");
}

/// Run the keyboard and input-mode checks, appending one line per check.
fn runKeyboard(session: *Session, timeout_ms: i32, out: *Report) SessionError!Status {
    var buf: [1024]u8 = undefined;
    var all = true;
    const Check = struct { name: []const u8, result: kitty_checks.Result };
    const checks = [_]Check{
        .{ .name = "kitty keyboard flags push/pop", .result = keyboard_checks.kittyKeyboardPushPop(session, timeout_ms, &buf) catch |e| return keyError(e) },
        .{ .name = "bracketed paste (2004) set/reset", .result = keyboard_checks.modeSetReset(session, timeout_ms, &buf, 2004) catch |e| return keyError(e) },
        .{ .name = "focus events (1004) set/reset", .result = keyboard_checks.modeSetReset(session, timeout_ms, &buf, 1004) catch |e| return keyError(e) },
    };
    for (checks) |c| {
        out.add(c.name, c.result) catch return error.WriteFailed;
        if (c.result.outcome != .pass) all = false;
    }
    return if (all) .all_passed else .some_failed;
}

/// Set and reset each mouse reporting mode, reading it back with DECRQM.
fn runMouse(session: *Session, timeout_ms: i32, out: *Report) SessionError!Status {
    var buf: [1024]u8 = undefined;
    var all = true;
    const Mode = struct { number: u32, name: []const u8 };
    const modes = [_]Mode{
        .{ .number = 1000, .name = "mouse button events (1000) set/reset" },
        .{ .number = 1002, .name = "mouse drag events (1002) set/reset" },
        .{ .number = 1003, .name = "mouse all-motion events (1003) set/reset" },
        .{ .number = 1006, .name = "mouse SGR coordinates (1006) set/reset" },
    };
    // 1000, 1002 and 1003 replace one another, so a check of one can switch
    // off another that was on. Note what was on, and put it back at the end.
    var was_on: [modes.len]bool = undefined;
    inline for (modes, 0..) |m, i| {
        was_on[i] = keyboard_checks.modeIsSet(session, timeout_ms, &buf, m.number) catch |e| return keyError(e);
    }
    // What was on is put back on every way out, an interruption too.
    defer for (modes, 0..) |m, i| {
        if (!was_on[i]) continue;
        var seq: [16]u8 = undefined;
        session.write(std.fmt.bufPrint(&seq, "\x1b[?{d}h", .{m.number}) catch continue) catch {};
    };
    inline for (modes) |m| {
        const r = keyboard_checks.modeSetReset(session, timeout_ms, &buf, m.number) catch |e| return keyError(e);
        out.add(m.name, r) catch return error.WriteFailed;
        if (r.outcome != .pass) all = false;
    }
    return if (all) .all_passed else .some_failed;
}

fn keyError(e: SessionError) SessionError!Status {
    return if (e == error.Interrupted) .interrupted else e;
}

/// Run the Kitty graphics checks, appending one line per check to `out`.
fn runGraphics(gpa: std.mem.Allocator, session: *Session, hints: caps.Hints, timeout_ms: i32, out: *Report) SessionError!Status {
    const o: kitty_checks.Options = .{ .mode = detect.passthroughFor(hints), .idle_timeout_ms = timeout_ms };
    var reply_buf: [1024]u8 = undefined;
    var all = true;

    const r = kitty_checks.transmit(session, o, &reply_buf) catch |e| switch (e) {
        error.Interrupted => return .interrupted,
        else => |other| return other,
    };
    out.add("kitty transmit (a=t, PNG)", r) catch return error.WriteFailed;
    const stored = r.outcome == .pass;
    if (!stored) all = false;

    // Control: an unknown image must be rejected, or the delete check below
    // would pass on a terminal that answers OK to everything.
    const control = kitty_checks.placeUnknown(session, o, &reply_buf) catch |e| switch (e) {
        error.Interrupted => return .interrupted,
        else => |other| return other,
    };
    out.add("kitty rejects an unknown image id (control)", control) catch return error.WriteFailed;
    if (control.outcome != .pass) all = false;

    // Checks that need the stored image. Deletion goes last: it removes it.
    const Dependent = struct { name: []const u8, run: *const fn (*Session, kitty_checks.Options, []u8) SessionError!kitty_checks.Result };
    const dependent = [_]Dependent{
        .{ .name = "kitty placement (a=p, 1x1 cells)", .run = &kitty_checks.place },
        .{ .name = "kitty placement with crop (x,y,w,h)", .run = &kitty_checks.placeCropped },
        .{ .name = "kitty a second image leaves the first", .run = &kitty_checks.secondKeepsFirst },
        .{ .name = "kitty two images at once, delete one", .run = &kitty_checks.multipleImages },
        .{ .name = "kitty delete by id (a=d,d=I)", .run = &kitty_checks.deleteThenPlace },
    };
    for (dependent) |d| {
        const dr: kitty_checks.Result = if (stored) d.run(session, o, &reply_buf) catch |e| switch (e) {
            error.Interrupted => return .interrupted,
            else => |other| return other,
        } else .{ .outcome = .skipped };
        out.add(d.name, dr) catch return error.WriteFailed;
        if (dr.outcome != .pass) all = false;
    }

    kitty_checks.deleteCheckImage(session, o) catch |e| switch (e) {
        error.Interrupted => return .interrupted,
        else => |other| return other,
    };

    // Other ways to hand over pixels; each is only a query, nothing is kept.
    const zlib: kitty_checks.Result = if (!stored)
        .{ .outcome = .skipped }
    else
        transfer.queryZlib(session, gpa, o) catch |e| switch (e) {
            error.OutOfMemory => .{ .outcome = .skipped, .message = "out of memory" },
            else => |se| return keyError(se),
        };
    out.add("kitty compressed data (o=z)", zlib) catch return error.WriteFailed;
    const shm: kitty_checks.Result = if (!stored)
        .{ .outcome = .skipped }
    else if (o.mode != .none or hints.ssh)
        .{ .outcome = .skipped, .message = "not tried over SSH or through a multiplexer" }
    else
        transfer.querySharedMemory(session, o) catch |e| return keyError(e);
    out.add("kitty shared memory transfer (t=s)", shm) catch return error.WriteFailed;
    // A skipped check here is not a failure: the situation rules it out.
    for ([_]kitty_checks.Result{ zlib, shm }) |x| {
        if (x.outcome == .fail or x.outcome == .no_reply) all = false;
    }
    return if (all) .all_passed else .some_failed;
}

/// Collects check results as text lines or as JSON objects.
const Report = struct {
    w: *Io.Writer,
    json: bool,
    count: usize = 0,

    fn add(r: *Report, name: []const u8, res: kitty_checks.Result) error{WriteFailed}!void {
        defer r.count += 1;
        if (!r.json) return line(r.w, name, res);
        r.w.writeAll(if (r.count == 0) "" else ",") catch return error.WriteFailed;
        r.w.writeAll("{\"name\":") catch return error.WriteFailed;
        core.json.writeString(r.w, name) catch return error.WriteFailed;
        r.w.print(",\"result\":\"{s}\",\"message\":", .{@tagName(res.outcome)}) catch return error.WriteFailed;
        core.json.writeString(r.w, res.message) catch return error.WriteFailed;
        r.w.writeByte('}') catch return error.WriteFailed;
    }
};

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
        w.writeAll(": ") catch return error.WriteFailed;
        w.writeAll(if (r.message.len > 0) r.message else "needs the transmission check to pass") catch return error.WriteFailed;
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

test "json report: one object per check, escaped, comma separated" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var rep: Report = .{ .w = &w, .json = true };
    try rep.add("a", .{ .outcome = .pass, .message = "OK" });
    try rep.add("b\"", .{ .outcome = .no_reply });
    try t.expectEqualStrings("{\"name\":\"a\",\"result\":\"pass\",\"message\":\"OK\"},{\"name\":\"b\\\"\",\"result\":\"no_reply\",\"message\":\"\"}", w.buffered());
}

test "Groups: names add up, repeats are harmless, unknown names are refused" {
    const t = std.testing;
    var g: Groups = .{};
    try t.expect(g.add("mouse") and g.add("graphics") and g.add("mouse"));
    try t.expectEqual(Groups{ .graphics = true, .mouse = true }, g);
    try t.expect(!g.add("clipboard"));
    try t.expect(!g.add(""));
    try t.expect(!g.add("default"));
}

test "the default groups are those the manual names, and every name is taken" {
    const t = std.testing;
    try t.expectEqual(Groups{ .graphics = true, .keyboard = true, .mouse = true, .screen = true, .charset = true }, Groups.default);
    // Each name selects its own group and no other.
    inline for (.{ "graphics", "keyboard", "mouse", "screen", "charset", "visual", "colors", "text", "input", "bench" }) |name| {
        var g: Groups = .{};
        try t.expect(g.add(name));
        var expected: Groups = .{};
        @field(expected, name) = true;
        try t.expectEqual(expected, g);
    }
}
