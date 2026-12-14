// SPDX-License-Identifier: GPL-2.0-or-later
//! vplay: play a video in the terminal over the Kitty graphics protocol.
//! ffmpeg (a child process) decodes, scales and converts the frames to raw
//! RGBA; each frame replaces the previous one under a single image id, and
//! the terminal's answer to a question sent after every frame says when it
//! has taken it. A frame that is already late when its turn comes is dropped,
//! so the picture keeps its time. No sound yet.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const probe = root.media.video.probe;
const play = root.media.video.play;
const kitty = root.protocol.kitty_graphics;
const kg = root.terminal.verify.kitty_graphics;
const Session = root.terminal.session.Session;
const require = root.terminal.require;
const frames_mod = root.media.video.frames;
const transfer = root.terminal.transfer;
const renderer = root.protocol.renderer;

const help_text =
    \\Usage: vplay [OPTION]... FILE
    \\Play a video in the terminal: with Kitty graphics, else made of characters.
    \\Needs ffprobe and ffmpeg from FFmpeg. There is no sound yet.
    \\
    \\  -w, --width=PX      widest frame sent, in pixels (default 960); larger
    \\                        frames look sharper and are slower to send
    \\  -r, --fps=N         frames per second to show (default: the video's own,
    \\                        at most 30; at most 60)
    \\  -s, --start=T       start T seconds in ([[H:]M:]S)
    \\  -l, --loop          play again when it ends
    \\      --medium=HOW    how frames travel: auto (default; shared memory if
    \\                        the terminal reads it, zlib over SSH, else
    \\                        inline), inline, zlib or shm
    \\  -p, --protocol=NAME auto (default), kitty or ansi (characters)
    \\  -q, --quiet         do not print the summary at the end
    \\  -t, --timeout=MS    wait at most MS milliseconds for the terminal
    \\                        (1-60000, default 500)
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Keys: q, Esc or Ctrl-C quit; space pauses and resumes.
    \\
    \\Exit status: 0 played to the end or quit with a key; 1 the video could not
    \\be played; 2 usage error; 3 ffmpeg or ffprobe is missing; 4 terminal I/O
    \\error; 5 the terminal lacks the protocol asked for, or refused a frame.
    \\
    \\Examples:
    \\  vplay clip.mp4
    \\  vplay --width=960 --fps=24 --start=1:30 film.mkv
    \\  vplay --loop animation.webm
    \\
    \\See vplay(1) in the manual (man vplay).
    \\
;

const max_fps: u32 = 60;
const default_fps_limit: u32 = 30;

pub fn main(ctx: cli.Context) u8 {
    var max_width: u32 = play.default_max_width;
    var fps_arg: ?u32 = null;
    var start: f64 = 0;
    var loop = false;
    var quiet = false;
    var medium: transfer.Request = .auto;
    var requested: ?renderer.Backend = null;
    var timeout_ms: i32 = 500;

    var json_in = false;
    var p = getopt.Parser.init(ctx, "hw:r:s:lqt:p:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "protocol", .arg = .required, .id = 'p' },
        .{ .name = "width", .arg = .required, .id = 'w' },
        .{ .name = "fps", .arg = .required, .id = 'r' },
        .{ .name = "start", .arg = .required, .id = 's' },
        .{ .name = "loop", .id = 'l' },
        .{ .name = "quiet", .id = 'q' },
        .{ .name = "medium", .arg = .required, .id = 1100 },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "vplay (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'w' => {
                max_width = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                if (max_width < 16 or max_width > 7680) return badValue(ctx, o.arg.?);
            },
            'r' => {
                const n = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                if (n < 1 or n > max_fps) return badValue(ctx, o.arg.?);
                fps_arg = n;
            },
            's' => start = frames_mod.parseTime(o.arg.?) orelse return badValue(ctx, o.arg.?),
            'l' => loop = true,
            'q' => quiet = true,
            'p' => requested = if (std.mem.eql(u8, o.arg.?, "auto")) null else if (std.mem.eql(u8, o.arg.?, "kitty")) .kitty else if (std.mem.eql(u8, o.arg.?, "ansi")) .ansi else {
                getopt.usageError(ctx, "invalid protocol: '{s}' (use auto, kitty or ansi)", .{o.arg.?});
                return 2;
            },
            1100 => medium = transfer.Request.parse(o.arg.?) orelse return badValue(ctx, o.arg.?),
            't' => {
                timeout_ms = std.fmt.parseInt(i32, o.arg.?, 10) catch 0;
                if (timeout_ms < 1 or timeout_ms > 60000) return badValue(ctx, o.arg.?);
            },
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .one = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }
    if (files.len > 1) {
        getopt.usageError(ctx, "extra operand '{s}'", .{files[1]});
        return 2;
    }
    const path = files[0];

    // What the video is.
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const info = probe.run(arena, ctx.io, path) catch |e| switch (e) {
        error.NotInstalled => {
            safe_text.warn(ctx, "ffprobe not found: install FFmpeg to play videos", .{});
            return 3;
        },
        else => {
            safe_text.warn(ctx, "{s}: {s}", .{ path, safe_text.whyNotReadable(ctx, path) });
            return 1;
        },
    };
    const video = for (info.streams) |s| {
        if (s.kind == .video and s.width != null and s.height != null and s.fps != null) break s;
    } else {
        safe_text.warn(ctx, "{s}: has no video to play", .{path});
        return 1;
    };

    // What the terminal can do.
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    const detected = root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = timeout_ms }) catch |e| switch (e) {
        error.Interrupted => return 130,
        else => {
            safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
            return 4;
        },
    };
    var display = renderer.Display.of(&detected);
    // Sixel and iTerm2 pictures are too slow to be video.
    if (display.backend != .kitty) display.backend = .ansi;
    if (requested) |want| {
        if (want == .kitty and hints.multiplexer != .none) {
            safe_text.warn(ctx, "vplay cannot use Kitty graphics through tmux or screen", .{});
            return 5;
        }
        if (want.protocol()) |proto| if (require.require(ctx, &detected, proto, .{ .allow_unknown = true })) |code| return code;
        display.backend = want;
    }
    const characters = if (display.backend == .kitty) null else display.colors;
    const term = root.terminal.size.query(Io.File.stdout()) orelse root.terminal.size.Size{
        .cols = 80,
        .rows = 24,
        .cell_width = root.terminal.size.default_cell_width,
        .cell_height = root.terminal.size.default_cell_height,
        .cell_known = false,
    };
    const shown = video.shownSize().?;
    var lay = play.layout(shown.width, shown.height, .{ .cols = term.cols, .rows = term.rows, .cell_width = term.cell_width, .cell_height = term.cell_height, .cell_known = term.cell_known }, max_width);
    if (characters != null) lay = lay.inCharacters();
    const fps = play.chooseRate(fps_arg, video.fps, default_fps_limit);

    var session = Session.open(ctx.io) catch {
        safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
        return 4;
    };
    var stats: Stats = .{};
    const outcome = playLoop(ctx, &session, path, video.index, lay, fps, start, loop, timeout_ms, &stats, true, medium, characters);
    session.close();

    if (!quiet) {
        safe_text.warn(ctx, "{d} frames shown, {d} dropped ({d}x{d} at {d} frames/s, {s})", .{ stats.shown, stats.dropped, lay.width, lay.height, fps, if (stats.method) |m| @tagName(m) else "as characters" });
    }
    return switch (outcome) {
        .ok => 0,
        .failed => 1,
        .no_ffmpeg => 3,
        .io => 4,
        .refused => 5,
        .interrupted => 0,
    };
}

fn badValue(ctx: cli.Context, arg: []const u8) u8 {
    getopt.usageError(ctx, "invalid value: '{s}'", .{arg});
    return 2;
}

pub const Stats = struct {
    /// How the last frame travelled.
    method: ?transfer.Method = null,
    shown: u64 = 0,
    dropped: u64 = 0,
};
pub const Outcome = enum { ok, failed, no_ffmpeg, io, refused, interrupted };

const Command = enum { none, quit, pause };

/// What the keys in `bytes` ask for. Arrows and other keys that send escape
/// sequences ask for nothing; only a lone Esc quits.
fn commandIn(bytes: []const u8) Command {
    var rest = bytes;
    var command: Command = .none;
    while (root.tui.input.next(rest)) |k| {
        rest = rest[k.len..];
        switch (k.key) {
            .escape => return .quit,
            .char => |c| switch (c) {
                'q', 'Q' => return .quit,
                ' ' => command = if (command == .pause) .none else .pause,
                else => {},
            },
            else => {},
        }
    }
    return command;
}

/// The keys, on the last row under the picture, in grey on black.
fn showControls(session: *Session, paused: bool) void {
    session.write("\x1b[999;1H\x1b[48;2;0;0;0m\x1b[38;2;160;160;160m\x1b[2K") catch return;
    session.write(if (paused) " Paused    Space resume    q or Esc quit" else " Space pause    q or Esc quit") catch return;
    session.write("\x1b[0m") catch {};
}

fn nowMs(io: Io, since: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(since.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds())) / 1e6;
}

/// Play `path` on `session`. With `alt_screen` the alternate screen is entered
/// and left here; without it the caller owns the screen, which is cleared
/// first and left cleared (only the picture is removed).
pub fn playLoop(ctx: cli.Context, session: *Session, path: []const u8, stream: u32, lay: play.Layout, fps: u32, start: f64, loop: bool, timeout_ms: i32, stats: *Stats, alt_screen: bool, medium: transfer.Request, characters: ?renderer.ansi.Colors) Outcome {
    const o: kg.Options = .{ .mode = .none, .idle_timeout_ms = timeout_ms };
    // Differs from run to run, so two players (or a player and icat) never
    // replace each other's picture.
    const picture_id = root.terminal.picture_id.forThisRun(ctx.io);
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const url = std.fmt.allocPrint(arena, "file:{s}", .{path}) catch return .failed;
    const argv = play.argv(arena, url, .{ .width = lay.width, .height = lay.height, .fps = fps, .start = start, .stream = stream }) catch return .failed;

    const frame_len = @as(usize, lay.width) * lay.height * 4;
    const frame = ctx.gpa.alloc(u8, frame_len) catch return .failed;
    defer ctx.gpa.free(frame);
    var req: Io.Writer.Allocating = .init(ctx.gpa);
    defer req.deinit();
    var reply_buf: [1024]u8 = undefined;
    var typed: kg.Typed = .{};

    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    const method: transfer.Method = if (characters != null) .inline_data else (transfer.choose(session, ctx.gpa, medium, hints.ssh, true, timeout_ms) catch |e|
        return if (e == error.Interrupted) .interrupted else .io) orelse {
        safe_text.warn(ctx, "the terminal cannot take frames through the requested medium", .{});
        return .refused;
    };

    // Alternate screen, cursor hidden, home, and black around the picture: a
    // colour of its own, so that no background picture or see-through window
    // shows there.
    session.write(if (alt_screen) "\x1b[?1049h\x1b[?25l" else "\x1b[?25l") catch return .io;
    session.write("\x1b[48;2;0;0;0m\x1b[2J\x1b[H\x1b[0m") catch return .io;
    if (characters == null) showControls(session, false);
    defer {
        var b: [128]u8 = undefined;
        var w = Io.Writer.fixed(&b);
        if (characters == null) {
            kitty.writeDeleteImage(&w, picture_id, true, .none) catch {};
            kitty.writeDeleteImage(&w, picture_id +% 1, true, .none) catch {};
        }
        session.write(w.buffered()) catch {};
        session.write(if (alt_screen) "\x1b[?25h\x1b[?1049l" else "\x1b[2J\x1b[H") catch {};
    }

    // Two image ids, used in turn: the next frame is complete under one id
    // before the other is deleted, so that no moment shows no picture (a
    // terminal may take a picture away while its replacement is still arriving).
    var flip = false;
    var outcome: Outcome = .ok;
    var round: u32 = 0;
    while (true) : (round += 1) {
        var child = std.process.spawn(ctx.io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }) catch |e| {
            if (e == error.FileNotFound) {
                safe_text.warn(ctx, "ffmpeg not found: install FFmpeg to play videos", .{});
                return .no_ffmpeg;
            }
            return .failed;
        };
        const stdout = child.stdout.?;
        // Counted from the first frame: ffmpeg takes a while to start, and
        // that must not make the opening frames late.
        var t_start = Io.Timestamp.now(ctx.io, .awake);
        const interval_ms: f64 = 1000.0 / @as(f64, @floatFromInt(fps));
        var n: u64 = 0; // frame number in this pass
        var paused_ms: f64 = 0;
        var ended_by_key = false;
        var got_any = false;
        frame_loop: while (true) {
            // Read one whole frame.
            var got: usize = 0;
            while (got < frame_len) {
                var bufs = [1][]u8{frame[got..]};
                const r = stdout.readStreaming(ctx.io, &bufs) catch 0;
                if (r == 0) break;
                got += r;
            }
            if (got < frame_len) break :frame_loop; // end of the video
            if (!got_any) t_start = Io.Timestamp.now(ctx.io, .awake);
            got_any = true;

            // Keys: those that came with the last frame's reply, and new ones.
            var key: [16]u8 = undefined;
            const kn = session.read(&key, 0) catch |e| switch (e) {
                error.Interrupted => {
                    ended_by_key = true;
                    break :frame_loop;
                },
                else => {
                    outcome = .io;
                    break :frame_loop;
                },
            };
            typed.add(key[0..kn]);
            var command = commandIn(typed.buf[0..typed.len]);
            typed.len = 0;
            if (command == .pause) {
                const t_pause = Io.Timestamp.now(ctx.io, .awake);
                showControls(session, true);
                while (true) {
                    const m = session.read(&key, 200) catch |e| switch (e) {
                        error.Interrupted => {
                            ended_by_key = true;
                            break :frame_loop;
                        },
                        else => {
                            outcome = .io;
                            break :frame_loop;
                        },
                    };
                    command = commandIn(key[0..m]);
                    if (command != .none) break;
                }
                paused_ms += nowMs(ctx.io, t_pause);
                showControls(session, false);
            }
            if (command == .quit) {
                ended_by_key = true;
                break :frame_loop;
            }

            // On time? A frame a whole interval late is dropped.
            const due = @as(f64, @floatFromInt(n)) * interval_ms + paused_ms;
            const now = nowMs(ctx.io, t_start);
            if (now > due + interval_ms) {
                stats.dropped += 1;
                n += 1;
                continue;
            }
            if (now < due) ctx.io.sleep(Io.Duration.fromNanoseconds(@intFromFloat((due - now) * 1e6)), .awake) catch {};

            req.clearRetainingCapacity();
            // Pictures of characters start each line at the left edge.
            const at: [2]u32 = if (characters == null) .{ lay.y + 1, lay.x + 1 } else .{ 1, 1 };
            req.writer.print("\x1b[{d};{d}H", .{ at[0], at[1] }) catch return .failed;
            if (characters) |colors| {
                renderer.ansi.write(&req.writer, frame, lay.width, lay.height, colors, 0) catch return .failed;
                session.write(req.written()) catch {
                    outcome = .io;
                    break :frame_loop;
                };
                stats.shown += 1;
                n += 1;
                continue;
            }
            // Inline frames stay RGBA, as dkconsole's maintainers advised;
            // the other methods send RGB.
            var ready = transfer.Prepared.init(ctx.io, ctx.gpa, method, lay.width, lay.height, frame);
            defer ready.deinit(ctx.io, ctx.gpa);
            var payload: []const u8 = frame;
            if (ready.method == .zlib) payload = ready.zipped.?;
            if (ready.method == .shared_memory) payload = ready.object.?.name();
            stats.method = ready.method;
            kitty.writeImage(&req.writer, payload, .{
                .format = if (ready.method != .inline_data and ready.solid) .rgb else .rgba,
                .zlib = ready.method == .zlib,
                .medium = if (ready.method == .shared_memory) .shared_memory else .direct,
                .width = lay.width,
                .height = lay.height,
                .columns = lay.side.columns,
                .rows = lay.side.rows,
                .id = if (flip) picture_id +% 1 else picture_id,
                .keep_cursor = true,
                .quiet = false,
                .report_errors = true,
            }) catch return .failed;
            const answer = kg.exchangeKeeping(session, req.written(), o, if (flip) picture_id +% 1 else picture_id, null, &reply_buf, &typed) catch |e| {
                outcome = if (e == error.Interrupted) .interrupted else .io;
                break :frame_loop;
            };
            if (answer) |a| if (!a.ok) {
                safe_text.warn(ctx, "the terminal refused a frame: {s}", .{a.message[0..@min(a.message.len, 80)]});
                outcome = .refused;
                break :frame_loop;
            };
            var gone: [64]u8 = undefined;
            var gw = Io.Writer.fixed(&gone);
            kitty.writeDeleteImage(&gw, if (flip) picture_id else picture_id +% 1, true, .none) catch {};
            session.write(gw.buffered()) catch {};
            flip = !flip;
            stats.shown += 1;
            n += 1;
        }
        root.media.stop.stop(&child, ctx.io);
        if (outcome != .ok) return outcome;
        if (ended_by_key) return .ok;
        if (!got_any) {
            safe_text.warn(ctx, "{s}: ffmpeg produced no frames", .{path});
            return .failed;
        }
        if (!loop) return .ok;
    }
}

test "help text names every option" {
    inline for (.{ "--width", "--fps", "--start", "--loop", "--quiet", "--timeout" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}

test "arrows do not quit" {
    const t = std.testing;
    try t.expectEqual(Command.none, commandIn("\x1b[C\x1b[D"));
    try t.expectEqual(Command.quit, commandIn("\x1b"));
    try t.expectEqual(Command.pause, commandIn("x "));
    try t.expectEqual(Command.quit, commandIn(" q"));
}
