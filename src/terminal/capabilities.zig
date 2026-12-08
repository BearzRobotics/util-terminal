// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Structured terminal capability results (ai/SPEC.md §7).

const std = @import("std");

/// How much is known about one capability. The ordering is not a ranking of
/// quality: `unsupported` and `unknown` are different answers.
pub const Status = enum {
    /// Not tested, or the terminal gave no usable answer.
    unknown,
    /// The terminal explicitly said it is unavailable, or (Kitty graphics and
    /// keyboard queries only) answered the end-of-batch query while ignoring
    /// that query. DECRQM silence is `unknown`: terminals exist that support a
    /// mode but never answer for it.
    unsupported,
    /// The terminal advertised the capability (for example a DA1 attribute or
    /// a recognised DECRQM mode) but nothing exercised it.
    supported,
    /// An active probe made the terminal do the thing and it worked.
    verified,

    pub fn usable(s: Status) bool {
        return s == .supported or s == .verified;
    }
};

pub const Multiplexer = enum { none, tmux, screen };

/// Facts taken from the environment. They are hints only (§7): they say what
/// the user's session claims, never what the terminal can do.
pub const Hints = struct {
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    colorterm: ?[]const u8 = null,
    multiplexer: Multiplexer = .none,
    ssh: bool = false,

    /// Read hints through `getenv`, a function from variable name to value.
    pub fn fromEnv(ctx: anytype, comptime getenv: fn (@TypeOf(ctx), []const u8) ?[]const u8) Hints {
        var h: Hints = .{
            .term = getenv(ctx, "TERM"),
            .term_program = getenv(ctx, "TERM_PROGRAM"),
            .colorterm = getenv(ctx, "COLORTERM"),
            .ssh = getenv(ctx, "SSH_CONNECTION") != null or getenv(ctx, "SSH_TTY") != null,
        };
        if (getenv(ctx, "TMUX") != null) {
            h.multiplexer = .tmux;
        } else if (getenv(ctx, "STY") != null) {
            h.multiplexer = .screen;
        } else if (h.term) |t| {
            if (std.mem.startsWith(u8, t, "screen")) h.multiplexer = .screen;
            if (std.mem.startsWith(u8, t, "tmux")) h.multiplexer = .tmux;
        }
        return h;
    }
};

pub const Graphics = struct {
    kitty: Status = .unknown,
    /// Kitty graphics with PNG data (`f=100`): the terminal decodes the PNG
    /// itself. Some terminals take raw pixels only.
    kitty_png: Status = .unknown,
    sixel: Status = .unknown,
    /// iTerm2 inline images have no query; always `unknown` until a probe exists.
    iterm2: Status = .unknown,
};

pub const Keyboard = struct {
    /// Kitty keyboard protocol (progressive enhancement).
    kitty: Status = .unknown,
    /// Bit flags from the query reply, valid when `kitty` is usable.
    kitty_flags: u32 = 0,
};

/// DEC private modes whose recognition is reported by DECRQM.
pub const Modes = struct {
    bracketed_paste: Status = .unknown, // 2004
    focus_events: Status = .unknown, // 1004
    sgr_mouse: Status = .unknown, // 1006
    synchronized_output: Status = .unknown, // 2026
    grapheme_clustering: Status = .unknown, // 2027
};

pub const Capabilities = struct {
    /// True when the end-of-batch reply (DA1) arrived, so absence of an
    /// answer to the other queries is meaningful.
    answered: bool = false,
    /// XTVERSION text such as `kitty(0.40.1)`, copied into `version_buf`.
    version_buf: [128]u8 = undefined,
    version_len: usize = 0,
    graphics: Graphics = .{},
    keyboard: Keyboard = .{},
    modes: Modes = .{},
    hints: Hints = .{},

    pub fn version(c: *const Capabilities) ?[]const u8 {
        return if (c.version_len == 0) null else c.version_buf[0..c.version_len];
    }

    pub fn setVersion(c: *Capabilities, text: []const u8) void {
        const n = @min(text.len, c.version_buf.len);
        @memcpy(c.version_buf[0..n], text[0..n]);
        c.version_len = n;
    }
};

test "usable" {
    try std.testing.expect(Status.verified.usable());
    try std.testing.expect(Status.supported.usable());
    try std.testing.expect(!Status.unknown.usable());
    try std.testing.expect(!Status.unsupported.usable());
}

test "version is bounded" {
    var c: Capabilities = .{};
    try std.testing.expect(c.version() == null);
    const long: [500]u8 = @splat('x');
    c.setVersion(&long);
    try std.testing.expectEqual(@as(usize, 128), c.version().?.len);
}

const TestEnv = struct {
    pairs: []const [2][]const u8,
    fn get(e: TestEnv, key: []const u8) ?[]const u8 {
        for (e.pairs) |p| if (std.mem.eql(u8, p[0], key)) return p[1];
        return null;
    }
};

test "hints" {
    const t = std.testing;
    const e: TestEnv = .{ .pairs = &.{ .{ "TERM", "xterm-kitty" }, .{ "TMUX", "/tmp/tmux-1000/default,1,0" }, .{ "SSH_TTY", "/dev/pts/3" } } };
    const h = Hints.fromEnv(e, TestEnv.get);
    try t.expectEqual(Multiplexer.tmux, h.multiplexer);
    try t.expect(h.ssh);
    try t.expectEqualStrings("xterm-kitty", h.term.?);
    const bare = Hints.fromEnv(TestEnv{ .pairs = &.{.{ "TERM", "screen-256color" }} }, TestEnv.get);
    try t.expectEqual(Multiplexer.screen, bare.multiplexer);
    try t.expect(!bare.ssh);
}
