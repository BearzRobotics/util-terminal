// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Run the capability probe against the controlling terminal.

const std = @import("std");
const Io = std.Io;
const probe = @import("probe.zig");
const passthrough = @import("../../protocol/common/passthrough.zig");
const caps = @import("../capabilities.zig");
const Session = @import("../session.zig").Session;
const SessionError = @import("../session.zig").Error;

pub const Options = struct {
    /// Longest silence tolerated while waiting for replies. Each received
    /// chunk restarts the wait; the buffer bound caps the total.
    idle_timeout_ms: i32 = 500,
};

/// How output must be wrapped to reach the terminal from this session.
pub fn passthroughFor(hints: caps.Hints) passthrough.Mode {
    return switch (hints.multiplexer) {
        .tmux => .tmux,
        // screen has a passthrough too, but it is not implemented.
        .screen, .none => .none,
    };
}

/// Probe the terminal on /dev/tty. The terminal is restored before returning,
/// on every path. Returns capabilities even when the terminal never answers
/// (everything `unknown`); errors only for I/O failures and Ctrl-C.
pub fn detect(io: Io, hints: caps.Hints, options: Options) SessionError!caps.Capabilities {
    var session = try Session.open(io);
    defer session.close();

    const mode = passthroughFor(hints);
    var request_buf: [1024]u8 = undefined;
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    try session.write(probe.requestFor(&request_buf, mode));
    while (len < buf.len and !probe.complete(buf[0..len])) {
        const n = try session.read(buf[len..], options.idle_timeout_ms);
        if (n == 0) break; // timed out
        len += n;
    }
    // tmux answers DA1 itself, long before the terminal outside tmux answers
    // the wrapped graphics query, so wait for that reply too (one more idle
    // timeout when passthrough is off and none ever comes).
    if (mode == .tmux) {
        while (len < buf.len and !(probe.hasGraphicsReply(buf[0..len]) and probe.hasPngReply(buf[0..len]))) {
            const n = try session.read(buf[len..], options.idle_timeout_ms);
            if (n == 0) break;
            len += n;
        }
    }
    return probe.interpret(buf[0..len], hints);
}
