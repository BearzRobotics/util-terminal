// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A raw-mode session on the controlling terminal.
//!
//! Opens /dev/tty (so queries work even when stdout is redirected), switches
//! it to non-canonical, no-echo, no-signal mode, and restores the previous
//! settings in `close`. ISIG is cleared on purpose: with signals disabled a
//! Ctrl-C arrives as byte 0x03, which `read` reports as `error.Interrupted`,
//! so the caller unwinds normally and the terminal is always restored.
//! Restoring uses TCSAFLUSH, which also discards replies that arrived late and
//! would otherwise show up at the shell prompt.
//!
//! SIGTERM, SIGHUP, SIGQUIT and SIGINT are caught for as long as a session is open and
//! also make `read` report `error.Interrupted`, so that they too end through
//! the caller's cleanup. A second one ends the program at once.
//!
//! std.Io has no terminal-mode or poll facility in Zig 0.17.1 (checked in
//! `lib/std/Io/File.zig`), so this file uses std.posix for poll and read, in
//! the same spirit as util-core's sys.zig. POSIX only: other platforms get
//! `error.Unsupported` from `open`.
//!
//! On Linux the terminal settings are read and written with the kernel's
//! ioctls, not `std.posix.tcgetattr`. When libc is linked (it is, for audio),
//! Zig 0.17.1 passes glibc the kernel's 44 byte `termios`, and glibc writes
//! its own 60 byte one: 16 bytes past the end, over whatever the caller had on
//! the stack. The kernel's ioctl matches the struct.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;
const input = @import("../tui/input.zig");

/// How long the rest of a key sequence split across reads is waited for.
const sequence_ms = 30;

fn getAttr(fd: posix.fd_t, out: *posix.termios) bool {
    if (builtin.os.tag != .linux) {
        out.* = posix.tcgetattr(fd) catch return false;
        return true;
    }
    while (true) switch (linux.errno(linux.tcgetattr(fd, out))) {
        .SUCCESS => return true,
        .INTR => continue,
        else => return false,
    };
}

/// Apply `settings` after output has drained, discarding unread input.
fn setAttr(fd: posix.fd_t, settings: posix.termios) bool {
    if (builtin.os.tag != .linux) {
        posix.tcsetattr(fd, .FLUSH, settings) catch return false;
        return true;
    }
    while (true) switch (linux.errno(linux.tcsetattr(fd, .FLUSH, &settings))) {
        .SUCCESS => return true,
        .INTR => continue,
        else => return false,
    };
}

pub const Error = error{
    /// No controlling terminal, or this platform is not supported.
    NoTerminal,
    Unsupported,
    /// The user pressed Ctrl-C (0x03 arrived while signals were disabled).
    Interrupted,
    ReadFailed,
    WriteFailed,
};

const ending_signals = [_]posix.SIG{ .TERM, .HUP, .QUIT, .INT };
var ending: std.atomic.Value(bool) = .init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    ending.store(true, .monotonic);
}

pub const Session = struct {
    file: Io.File,
    io: Io,
    saved: posix.termios,
    /// What the signals did before; null for one that was ignored (nohup).
    old_actions: [ending_signals.len]?posix.Sigaction = @splat(null),
    /// The start of a sequence that did not fit the caller's buffer.
    held: [32]u8 = undefined,
    held_len: usize = 0,

    pub fn open(io: Io) Error!Session {
        if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.Unsupported;
        const file = Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch return error.NoTerminal;
        return openOn(io, file);
    }

    /// Raw mode on `file`, which `close` closes. Closed here on failure.
    fn openOn(io: Io, file: Io.File) Error!Session {
        errdefer file.close(io);
        var saved: posix.termios = undefined;
        if (!getAttr(file.handle, &saved)) return error.NoTerminal;
        var raw = saved;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.cc[@backingInt(posix.V.MIN)] = 0;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        if (!setAttr(file.handle, raw)) return error.NoTerminal;
        var s: Session = .{ .file = file, .io = io, .saved = saved };
        ending.store(false, .monotonic);
        // No SA_RESTART: a wait for input is cut short.
        const action: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESETHAND,
        };
        for (ending_signals, &s.old_actions) |sig, *old| {
            var was: posix.Sigaction = undefined;
            posix.sigaction(sig, null, &was);
            if (was.handler.handler == posix.SIG.IGN) continue;
            old.* = was;
            posix.sigaction(sig, &action, null);
        }
        return s;
    }

    /// Restore the terminal and close it. Always call, typically via `defer`.
    pub fn close(s: *Session) void {
        _ = setAttr(s.file.handle, s.saved);
        for (ending_signals, s.old_actions) |sig, old| if (old) |was| posix.sigaction(sig, &was, null);
        s.file.close(s.io);
    }

    pub fn write(s: *Session, bytes: []const u8) Error!void {
        s.file.writeStreamingAll(s.io, bytes) catch return error.WriteFailed;
    }

    /// Wait up to `timeout_ms` for input and read what is available. Returns 0
    /// on timeout. A key or mouse sequence that arrives in pieces, or does not
    /// fit `buf`, is not split between two results. Fails with `Interrupted`
    /// if Ctrl-C is among the bytes or a signal asks the program to end, and
    /// with `ReadFailed` once the terminal has hung up.
    pub fn read(s: *Session, buf: []u8, timeout_ms: i32) Error!usize {
        var n: usize = @min(s.held_len, buf.len);
        @memcpy(buf[0..n], s.held[0..n]);
        s.held_len = 0;
        if (n == 0) {
            n = try s.readSome(buf, timeout_ms);
            if (n == 0) return 0;
        }
        while (n < buf.len and input.unfinished(buf[0..n]) > 0) {
            const more = try s.readSome(buf[n..], sequence_ms);
            if (more == 0) return n;
            n += more;
        }
        // Full, and cut in the middle of something: keep that for next time.
        const tail = input.unfinished(buf[0..n]);
        if (n == buf.len and tail > 0 and tail < n and tail <= s.held.len) {
            @memcpy(s.held[0..tail], buf[n - tail ..][0..tail]);
            s.held_len = tail;
            n -= tail;
        }
        return n;
    }

    /// One wait and one read, as `read` describes.
    fn readSome(s: *Session, buf: []u8, timeout_ms: i32) Error!usize {
        var fds = [1]posix.pollfd{.{ .fd = s.file.handle, .events = posix.POLL.IN, .revents = 0 }};
        if (ending.load(.monotonic)) return error.Interrupted;
        // Not std.posix.poll, which waits again when a signal arrives.
        const ready = if (builtin.os.tag == .linux) blk: {
            const rc = linux.poll(&fds, 1, timeout_ms);
            break :blk switch (linux.errno(rc)) {
                .SUCCESS => rc,
                .INTR => 0,
                else => return error.ReadFailed,
            };
        } else posix.poll(&fds, timeout_ms) catch return error.ReadFailed;
        if (ending.load(.monotonic)) return error.Interrupted;
        if (ready == 0) return 0;
        const n = posix.read(s.file.handle, buf) catch return error.ReadFailed;
        // Ready with nothing to read: the other end is gone. Returned as 0 it
        // would pass for a timeout, over and over.
        if (n == 0) return error.ReadFailed;
        if (std.mem.indexOfScalar(u8, buf[0..n], 0x03) != null) return error.Interrupted;
        return n;
    }
};

// This does not catch the overflow described at the top, which happens inside
// std.posix.tcgetattr's own frame; that shows in ReleaseSafe builds, which
// abort with "buffer overflow detected" when they open the terminal.
test "terminal settings can be read and written back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    const pty = Io.Dir.openFileAbsolute(t.io, "/dev/ptmx", .{ .mode = .read_write }) catch return error.SkipZigTest;
    defer pty.close(t.io);
    var settings: posix.termios = undefined;
    try t.expect(getAttr(pty.handle, &settings));
    // A change is what shows the write happened.
    settings.lflag.ECHO = !settings.lflag.ECHO;
    try t.expect(setAttr(pty.handle, settings));
    var now: posix.termios = undefined;
    try t.expect(getAttr(pty.handle, &now));
    try t.expectEqual(settings.lflag.ECHO, now.lflag.ECHO);
}

test "open puts the terminal in raw mode and close puts it back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    const pty = Io.Dir.openFileAbsolute(t.io, "/dev/ptmx", .{ .mode = .read_write }) catch return error.SkipZigTest;
    // A second handle to look at the settings when the session is closed.
    const spy = linux.dup(pty.handle);
    if (linux.errno(spy) != .SUCCESS) {
        pty.close(t.io);
        return error.SkipZigTest;
    }
    const spy_fd: posix.fd_t = @intCast(spy);
    defer _ = linux.close(spy_fd);
    var before: posix.termios = undefined;
    try t.expect(getAttr(spy_fd, &before));
    before.lflag.ICANON = true;
    before.lflag.ECHO = true;
    before.lflag.ISIG = true;
    try t.expect(setAttr(spy_fd, before));

    var s = try Session.openOn(t.io, pty);
    var raw: posix.termios = undefined;
    try t.expect(getAttr(spy_fd, &raw));
    try t.expect(!raw.lflag.ICANON and !raw.lflag.ECHO and !raw.lflag.ISIG);
    s.close();
    var after: posix.termios = undefined;
    try t.expect(getAttr(spy_fd, &after));
    try t.expect(after.lflag.ICANON and after.lflag.ECHO and after.lflag.ISIG);
    try t.expectEqual(before.lflag, after.lflag);
}
