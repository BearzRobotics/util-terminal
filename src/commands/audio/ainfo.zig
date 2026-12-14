// SPDX-License-Identifier: GPL-2.0-or-later
//! ainfo: display audio file metadata read in pure Zig (no backend needed).
//! Thin frontend over `media/audio/info.zig`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const audio = root.media.audio.info;

const head_bytes = 256 * 1024;
const tail_bytes = 64 * 1024;

const help_text =
    \\Usage: ainfo [OPTION]... FILE...
    \\Display the format, codec, duration, sample rate, channels, bit rate and
    \\tags of audio files (WAV, FLAC, MP3, Ogg Vorbis and Opus). Only the start
    \\and end of each file are read; nothing is decoded and no other program is
    \\needed.
    \\
    \\  -a, --all           list all the tags: every ID3 frame, Vorbis comment and
    \\                      WAV item (custom ones too)
    \\  -j, --json[=lines]  write a JSON array with one object per file
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 success; 1 a file could not be read or is not recognised
    \\audio; 2 usage error; 4 output error.
    \\
    \\Examples:
    \\  ainfo song.flac
    \\  ainfo -j *.mp3 > library.json
    \\
    \\See ainfo(1) in the manual (man ainfo).
    \\
;

pub fn main(ctx: cli.Context) u8 {
    var as_json: ?root.pipeline.Json = null;
    var json_in = false;
    var all = false;
    var p = getopt.Parser.init(ctx, "hja", &.{
        .{ .name = "all", .id = 'a' },
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "json", .arg = .optional, .id = 'j' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "ainfo (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'a' => all = true,
            'j' => as_json = root.pipeline.jsonValue(ctx, o.arg) orelse return 2,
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

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    root.pipeline.begin(w, as_json) catch return 4;
    var status: u8 = 0;
    var shown: usize = 0;
    for (files) |path| {
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const file = Io.Dir.cwd().openFile(ctx.io, path, .{}) catch |e| {
            switch (e) {
                error.FileNotFound => safe_text.warn(ctx, "{s}: no such file", .{path}),
                else => safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) }),
            }
            status = 1;
            continue;
        };
        defer file.close(ctx.io);
        const size = (file.stat(ctx.io) catch {
            safe_text.warn(ctx, "{s}: cannot read", .{path});
            status = 1;
            continue;
        }).size;
        const head = a.alloc(u8, @intCast(@min(size, head_bytes))) catch {
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        };
        const hn = file.readPositionalAll(ctx.io, head, 0) catch {
            safe_text.warn(ctx, "{s}: cannot read", .{path});
            status = 1;
            continue;
        };
        var tail: []u8 = &.{};
        if (size > head_bytes) {
            const tn: usize = @intCast(@min(size - head_bytes, tail_bytes));
            const t = a.alloc(u8, tn) catch {
                safe_text.warn(ctx, "out of memory", .{});
                return 1;
            };
            const n = file.readPositionalAll(ctx.io, t, size - tn) catch 0;
            tail = t[0..n];
        }
        // A file that fits in the head has its end there too.
        if (size <= head_bytes) tail = head[hn -| tail_bytes..hn];
        const info = (audio.read(a, head[0..hn], tail, size) catch {
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        }) orelse {
            safe_text.warn(ctx, "{s}: not a recognised audio file (WAV, FLAC, MP3 and Ogg are read)", .{path});
            status = 1;
            continue;
        };
        const entries: ?[]const root.media.meta.Entry = if (all) (root.media.audio.meta.collect(a, head[0..hn], tail, info) catch {
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        }) else null;
        if (as_json != null) {
            root.pipeline.separate(w, as_json, shown == 0) catch return 4;
            audio.writeJsonWith(w, path, size, info, entries) catch return 4;
            root.pipeline.finish(w, as_json) catch return 4;
        } else {
            if (shown > 0) w.writeByte('\n') catch return 4;
            audio.writeTextWith(w, path, size, info, entries) catch return 4;
        }
        shown += 1;
    }
    root.pipeline.end(w, as_json) catch return 4;
    w.flush() catch return 4;
    return status;
}
