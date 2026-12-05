// SPDX-License-Identifier: GPL-2.0-or-later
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
//! std.Io has no terminal-mode or poll facility in Zig 0.17.1 (checked in
//! `lib/std/Io/File.zig`), so this file uses std.posix for tcgetattr,
//! tcsetattr, poll and read, in the same spirit as util-core's sys.zig.
//! POSIX only: other platforms get `error.Unsupported` from `open`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const Error = error{
    /// No controlling terminal, or this platform is not supported.
    NoTerminal,
    Unsupported,
    /// The user pressed Ctrl-C (0x03 arrived while signals were disabled).
    Interrupted,
    ReadFailed,
    WriteFailed,
};

pub const Session = struct {
    file: Io.File,
    io: Io,
    saved: posix.termios,

    pub fn open(io: Io) Error!Session {
        if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.Unsupported;
        const file = Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write }) catch return error.NoTerminal;
        errdefer file.close(io);
        const saved = posix.tcgetattr(file.handle) catch return error.NoTerminal;
        var raw = saved;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.cc[@backingInt(posix.V.MIN)] = 0;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        posix.tcsetattr(file.handle, .FLUSH, raw) catch return error.NoTerminal;
        return .{ .file = file, .io = io, .saved = saved };
    }

    /// Restore the terminal and close it. Always call, typically via `defer`.
    pub fn close(s: *Session) void {
        posix.tcsetattr(s.file.handle, .FLUSH, s.saved) catch {};
        s.file.close(s.io);
    }

    pub fn write(s: *Session, bytes: []const u8) Error!void {
        s.file.writeStreamingAll(s.io, bytes) catch return error.WriteFailed;
    }

    /// Wait up to `timeout_ms` for input and read what is available. Returns 0
    /// on timeout. Fails with `Interrupted` if Ctrl-C is among the bytes.
    pub fn read(s: *Session, buf: []u8, timeout_ms: i32) Error!usize {
        var fds = [1]posix.pollfd{.{ .fd = s.file.handle, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&fds, timeout_ms) catch return error.ReadFailed;
        if (ready == 0) return 0;
        const n = posix.read(s.file.handle, buf) catch return error.ReadFailed;
        if (std.mem.indexOfScalar(u8, buf[0..n], 0x03) != null) return error.Interrupted;
        return n;
    }
};
