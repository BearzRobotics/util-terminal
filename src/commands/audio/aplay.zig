// SPDX-License-Identifier: GPL-2.0-or-later
//! aplay: play audio files. WAV, FLAC and MP3 are decoded by vendored C
//! decoders in a child process; anything else, if FFmpeg is installed, by
//! ffmpeg as a child process. Sound goes out through miniaudio.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const decode = root.media.audio.decode;
const ua = root.media.audio.ua;

const help_text =
    \\Usage: aplay [OPTION]... FILE...
    \\Play audio files one after another. WAV, FLAC and MP3 are decoded without
    \\any other program; other formats need ffmpeg (FFmpeg) to be installed.
    \\
    \\  -b, --backend=NAME  auto (default), native or ffmpeg
    \\  -q, --quiet         do not print what is being played
    \\      --null          play to a silent device that keeps real time
    \\                        (for testing; no sound is made)
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 all files played; 1 a file could not be played; 2 usage
    \\error; 3 no audio output device, or FFmpeg is needed and missing.
    \\
    \\Examples:
    \\  aplay song.flac
    \\  aplay --backend=native ~/Music/*.mp3
    \\  aplay lecture.m4a
    \\
    \\See aplay(1) in the manual (man aplay).
    \\
;

const Backend = enum { auto, native, ffmpeg };

pub fn main(ctx: cli.Context) u8 {
    var backend: Backend = .auto;
    var quiet = false;
    var use_null = false;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hb:q", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "backend", .arg = .required, .id = 'b' },
        .{ .name = "quiet", .id = 'q' },
        .{ .name = "null", .id = 1100 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "aplay (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'b' => backend = std.meta.stringToEnum(Backend, o.arg.?) orelse {
                getopt.usageError(ctx, "invalid backend: '{s}' (use auto, native or ffmpeg)", .{o.arg.?});
                return 2;
            },
            'q' => quiet = true,
            1100 => use_null = true,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{})) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }

    var status: u8 = 0;
    for (files) |path| {
        switch (playOne(ctx, path, backend, quiet, use_null)) {
            .ok => {},
            .failed => status = if (status == 0) 1 else status,
            .no_device => return 3,
            .no_ffmpeg => status = 3,
        }
    }
    return status;
}

const Result = enum { ok, failed, no_device, no_ffmpeg };

fn playOne(ctx: cli.Context, path: []const u8, backend: Backend, quiet: bool, use_null: bool) Result {
    var head: [16]u8 = undefined;
    const n = readHead(ctx, path, &head) orelse return .failed;
    const native_ok = decode.Stream.nativeCandidate(head[0..n]);

    var stream: decode.Stream = undefined;
    var opened = false;
    if (backend != .ffmpeg and native_ok) {
        if (decode.Stream.openNative(path)) |s| {
            stream = s;
            opened = true;
        } else |e| switch (e) {
            error.Unsupported => if (backend == .native) {
                safe_text.warn(ctx, "{s}: cannot be decoded (damaged or an unsupported variant)", .{path});
                return .failed;
            },
            else => {
                safe_text.warn(ctx, "{s}: cannot start the decoder: {s}", .{ path, @errorName(e) });
                return .failed;
            },
        }
    }
    if (!opened) {
        if (backend == .native) {
            safe_text.warn(ctx, "{s}: not a WAV, FLAC or MP3 file (try --backend=auto to use ffmpeg)", .{path});
            return .failed;
        }
        if (decode.Stream.openFfmpeg(ctx.io, path)) |s| {
            stream = s;
        } else |e| switch (e) {
            error.NotInstalled => {
                safe_text.warn(ctx, "{s}: needs ffmpeg to be played; install FFmpeg", .{path});
                return .no_ffmpeg;
            },
            else => {
                safe_text.warn(ctx, "{s}: cannot start ffmpeg: {s}", .{ path, @errorName(e) });
                return .failed;
            },
        }
    }

    const out = ua.ua_out_open(stream.rate, stream.channels, @intFromBool(use_null)) orelse {
        _ = stream.close(false);
        safe_text.warn(ctx, "cannot open an audio output device", .{});
        return .no_device;
    };
    if (!quiet) describe(ctx, path, stream);

    var buf: [4096 * 8]i16 = undefined;
    var frames_played: u64 = 0;
    while (true) {
        const got = stream.read(&buf);
        if (got == 0) break;
        _ = ua.ua_out_write(out, &buf, got);
        frames_played += got;
    }
    ua.ua_out_drain(out);
    ua.ua_out_close(out);
    const clean = stream.close(true);
    if (frames_played == 0) {
        safe_text.warn(ctx, "{s}: no audio could be decoded from this file", .{path});
        return .failed;
    }
    if (!clean) {
        safe_text.warn(ctx, "{s}: the decoder stopped early; the file may be damaged", .{path});
        return .failed;
    }
    return .ok;
}

fn describe(ctx: cli.Context, path: []const u8, s: decode.Stream) void {
    if (s.total_frames > 0) {
        const secs = s.total_frames / s.rate;
        safe_text.warn(ctx, "{s}: {d} Hz, {d} ch, {d}:{d:0>2}", .{ path, s.rate, s.channels, secs / 60, secs % 60 });
    } else safe_text.warn(ctx, "{s}: {d} Hz, {d} ch", .{ path, s.rate, s.channels });
}

fn readHead(ctx: cli.Context, path: []const u8, buf: []u8) ?usize {
    const file = Io.Dir.cwd().openFile(ctx.io, path, .{}) catch |e| {
        switch (e) {
            error.FileNotFound => safe_text.warn(ctx, "{s}: no such file", .{path}),
            else => safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) }),
        }
        return null;
    };
    defer file.close(ctx.io);
    return file.readPositionalAll(ctx.io, buf, 0) catch {
        safe_text.warn(ctx, "{s}: cannot read", .{path});
        return null;
    };
}
