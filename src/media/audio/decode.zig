// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Audio decoding to 16-bit PCM, without ever parsing a file in this process.
//!
//! Two sources, the same `Stream`:
//!   - native: WAV, FLAC and MP3 through the vendored C decoders, in a forked
//!     child that writes PCM into a pipe (a damaged file can crash only the
//!     child);
//!   - ffmpeg: any format ffmpeg reads, run as a child process that writes raw
//!     PCM to its standard output (decision 0007). Optional.
//! Linux only for the native source.

const std = @import("std");
const child_limit = @import("../child_limit.zig");
const builtin = @import("builtin");
const Io = std.Io;
const linux = std.os.linux;
const ua = @import("ua.zig");
const stop = @import("../stop.zig").stop;

pub const Error = error{ Unsupported, NotInstalled, PathTooLong, NoChild, OutOfMemory };

/// What the ffmpeg source converts to.
pub const ffmpeg_rate: u32 = 48000;
pub const ffmpeg_channels: u32 = 2;

const Header = extern struct { rate: u32, channels: u32, total_frames: u64 };

/// Longest the native decoder child may use the CPU, and most memory it may take.
const child_cpu_seconds = 4 * 3600;
const child_memory_bytes: u64 = 2 << 30;

pub const Stream = struct {
    rate: u32,
    channels: u32,
    /// 0 when not known.
    total_frames: u64,
    source: Source,

    const Source = union(enum) {
        native: struct { fd: i32, pid: i32 },
        ffmpeg: struct { child: std.process.Child, io: Io },
    };

    /// Whether the native decoders can be tried on `path` (by its first bytes).
    pub fn nativeCandidate(head: []const u8) bool {
        if (head.len >= 12 and std.mem.eql(u8, head[0..4], "RIFF") and std.mem.eql(u8, head[8..12], "WAVE")) return true;
        if (head.len >= 4 and std.mem.eql(u8, head[0..4], "fLaC")) return true;
        // MP3: an ID3 tag or a frame sync.
        if (head.len >= 3 and std.mem.eql(u8, head[0..3], "ID3")) return true;
        return head.len >= 2 and head[0] == 0xFF and head[1] & 0xE0 == 0xE0;
    }

    /// Start the native decoder child for `path`.
    pub fn openNative(path: []const u8) Error!Stream {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        var z: [4096]u8 = undefined;
        if (path.len >= z.len) return error.PathTooLong;
        @memcpy(z[0..path.len], path);
        z[path.len] = 0;
        const zpath: [*:0]const u8 = @ptrCast(&z);

        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.NoChild;
        const forked = linux.fork();
        if (linux.errno(forked) != .SUCCESS) {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            return error.NoChild;
        }
        if (forked == 0) {
            // The child: never returns. Its stderr is closed so a crash prints nothing.
            // Without the read end, writing fails once the parent is gone.
            _ = linux.close(fds[0]);
            childMain(zpath, fds[1]);
        }
        _ = linux.close(fds[1]);
        const pid: i32 = @intCast(forked);
        var h: Header = undefined;
        if (!readAll(fds[0], std.mem.asBytes(&h)) or h.rate == 0 or h.channels == 0) {
            _ = linux.close(fds[0]);
            _ = reap(pid, true);
            return error.Unsupported;
        }
        return .{ .rate = h.rate, .channels = h.channels, .total_frames = h.total_frames, .source = .{ .native = .{ .fd = fds[0], .pid = pid } } };
    }

    /// The command that decodes any file to 48 kHz stereo: only `file:` names
    /// may be read, whatever a playlist or a container inside names.
    pub fn ffmpegArgv(url: []const u8) [18][]const u8 {
        return .{ "ffmpeg", "-v", "error", "-nostdin", "-protocol_whitelist", "file", "-i", url, "-vn", "-sn", "-dn", "-f", "s16le", "-ar", "48000", "-ac", "2", "pipe:1" };
    }

    /// Start ffmpeg converting `path` to 48 kHz stereo PCM.
    pub fn openFfmpeg(io: Io, path: []const u8) Error!Stream {
        var url_buf: [4200]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "file:{s}", .{path}) catch return error.PathTooLong;
        const child = std.process.spawn(io, .{
            .argv = &ffmpegArgv(url),
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |e| return switch (e) {
            error.FileNotFound => error.NotInstalled,
            error.OutOfMemory => error.OutOfMemory,
            else => error.NoChild,
        };
        return .{ .rate = ffmpeg_rate, .channels = ffmpeg_channels, .total_frames = 0, .source = .{ .ffmpeg = .{ .child = child, .io = io } } };
    }

    /// Read up to `out.len / channels` whole frames; 0 at the end.
    pub fn read(s: *Stream, out: []i16) usize {
        const frame_bytes = s.channels * 2;
        const want = (out.len / s.channels) * frame_bytes;
        const bytes = std.mem.sliceAsBytes(out)[0..want];
        var got: usize = 0;
        while (got < want) {
            const n = switch (s.source) {
                .native => |n| blk: {
                    const rc = linux.read(n.fd, bytes[got..].ptr, want - got);
                    if (linux.errno(rc) == .INTR) continue;
                    break :blk if (linux.errno(rc) == .SUCCESS) rc else 0;
                },
                .ffmpeg => |*f| blk: {
                    const file = f.child.stdout orelse break :blk 0;
                    var bufs = [1][]u8{bytes[got..]};
                    break :blk file.readStreaming(f.io, &bufs) catch 0;
                },
            };
            if (n == 0) break;
            got += n;
        }
        return got / frame_bytes;
    }

    /// Stop the source and release it. True if it ended normally (not crashed
    /// or killed), judged only when it was read to the end.
    pub fn close(s: *Stream, read_to_end: bool) bool {
        switch (s.source) {
            .native => |n| {
                _ = linux.close(n.fd);
                return reap(n.pid, !read_to_end);
            },
            .ffmpeg => |*f| {
                if (!read_to_end) {
                    stop(&f.child, f.io);
                    return true;
                }
                const term = f.child.wait(f.io) catch return false;
                return term.success();
            },
        }
    }
};

fn readAll(fd: i32, buf: []u8) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const rc = linux.read(fd, buf[got..].ptr, buf.len - got);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (rc == 0) return false;
        got += rc;
    }
    return true;
}

/// Wait for the child; kill it first if `kill`. True if it exited with 0.
fn reap(pid: i32, kill: bool) bool {
    if (kill) _ = linux.kill(pid, .KILL);
    var status: i32 = 0;
    while (true) {
        switch (linux.errno(linux.waitpid(pid, &status, 0))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return false,
        }
    }
    const raw: u32 = @bitCast(status);
    return linux.W.IFEXITED(raw) and linux.W.EXITSTATUS(raw) == 0;
}

fn writeAll(fd: i32, bytes: []const u8) bool {
    var put: usize = 0;
    while (put < bytes.len) {
        const rc = linux.write(fd, bytes[put..].ptr, bytes.len - put);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        put += rc;
    }
    return true;
}

/// Body of the decoder child. Exits the process.
fn childMain(path: [*:0]const u8, out_fd: i32) noreturn {
    _ = linux.setrlimit(.CPU, &.{ .cur = child_cpu_seconds, .max = child_cpu_seconds });
    child_limit.allow(child_memory_bytes);
    _ = linux.close(2);
    var h: Header = .{ .rate = 0, .channels = 0, .total_frames = 0 };
    var rate: u32 = 0;
    var channels: u32 = 0;
    var total: u64 = 0;
    const dec = ua.ua_dec_open(path, &rate, &channels, &total) orelse {
        _ = writeAll(out_fd, std.mem.asBytes(&h));
        linux.exit_group(1);
    };
    h = .{ .rate = rate, .channels = channels, .total_frames = total };
    if (!writeAll(out_fd, std.mem.asBytes(&h))) linux.exit_group(1);
    var buf: [4096 * 8]i16 = undefined;
    const per = buf.len / channels;
    while (true) {
        const n = ua.ua_dec_read(dec, &buf, per);
        if (n == 0) break;
        if (n > per) linux.exit_group(1);
        if (!writeAll(out_fd, std.mem.sliceAsBytes(buf[0 .. n * channels]))) linux.exit_group(1);
    }
    ua.ua_dec_close(dec);
    linux.exit_group(0);
}

test "the decoding ffmpeg may read only files, and names its input after that" {
    const a = Stream.ffmpegArgv("file:x.wav");
    var white: ?usize = null;
    var input: ?usize = null;
    for (a, 0..) |x, i| {
        if (std.mem.eql(u8, x, "-protocol_whitelist")) white = i;
        if (std.mem.eql(u8, x, "-i")) input = i;
    }
    try std.testing.expect(white.? + 2 == input.?);
    try std.testing.expectEqualStrings("file", a[white.? + 1]);
    try std.testing.expectEqualStrings("file:x.wav", a[input.? + 1]);
}

test "native decoders are tried only for files that look like WAV, FLAC or MP3" {
    const t = std.testing;
    try t.expect(Stream.nativeCandidate("RIFF\x00\x00\x00\x00WAVEfmt "));
    try t.expect(Stream.nativeCandidate("fLaC\x00\x00"));
    try t.expect(Stream.nativeCandidate("ID3\x03\x00"));
    try t.expect(Stream.nativeCandidate("\xff\xfb\x90\x00"));
    try t.expect(!Stream.nativeCandidate("OggS\x00\x02"));
    try t.expect(!Stream.nativeCandidate("RIFF\x00\x00\x00\x00AVI "));
    try t.expect(!Stream.nativeCandidate(""));
}
