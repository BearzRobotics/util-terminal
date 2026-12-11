// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Shared "this command needs protocol X" check.
//!
//! A command that cannot work without a protocol must stop, say which
//! protocol is missing and why it believes so, and exit with
//! `exit_unsupported_protocol`, so scripts can tell this apart from usage
//! errors (2) and I/O errors (4).
//!
//! Policy:
//!   - `unsupported`: always refused. The terminal said no (or ignored the
//!     query after answering the end-of-batch query).
//!   - `unknown`: refused unless the caller allows it. Automatic selection
//!     must not allow it; an explicit user choice (`--protocol kitty`) may,
//!     because the user may know better than a silent terminal.
//!   - `supported` / `verified`: accepted.

const std = @import("std");
const caps = @import("capabilities.zig");
const cli = @import("util_core").cli;
const safe_text = @import("../safe_text.zig");

/// Exit status when a required protocol is unavailable. Documented in each
/// command's manual page under EXIT STATUS.
pub const exit_unsupported_protocol: u8 = 5;

pub const Protocol = enum {
    kitty_graphics,
    sixel,
    iterm2_images,
    kitty_keyboard,
    bracketed_paste,
    focus_events,
    sgr_mouse,
    synchronized_output,

    /// Human-readable name used in diagnostics.
    pub fn title(p: Protocol) []const u8 {
        return switch (p) {
            .kitty_graphics => "Kitty graphics protocol",
            .sixel => "Sixel graphics",
            .iterm2_images => "iTerm2 inline images",
            .kitty_keyboard => "Kitty keyboard protocol",
            .bracketed_paste => "bracketed paste (mode 2004)",
            .focus_events => "focus events (mode 1004)",
            .sgr_mouse => "SGR mouse reporting (mode 1006)",
            .synchronized_output => "synchronized output (mode 2026)",
        };
    }
};

pub fn statusOf(c: *const caps.Capabilities, p: Protocol) caps.Status {
    return switch (p) {
        .kitty_graphics => c.graphics.kitty,
        .sixel => c.graphics.sixel,
        .iterm2_images => c.graphics.iterm2,
        .kitty_keyboard => c.keyboard.kitty,
        .bracketed_paste => c.modes.bracketed_paste,
        .focus_events => c.modes.focus_events,
        .sgr_mouse => c.modes.sgr_mouse,
        .synchronized_output => c.modes.synchronized_output,
    };
}

pub const Options = struct {
    /// Accept `unknown` (explicit user override).
    allow_unknown: bool = false,
};

/// True when the protocol may be used under `options`.
pub fn allowed(c: *const caps.Capabilities, p: Protocol, options: Options) bool {
    return switch (statusOf(c, p)) {
        .supported, .verified => true,
        .unknown => options.allow_unknown,
        .unsupported => false,
    };
}

/// Format the diagnostic for an unavailable protocol (without the leading
/// "program: "). `buf` should be at least 256 bytes.
pub fn message(buf: []u8, c: *const caps.Capabilities, p: Protocol) []const u8 {
    const why = switch (statusOf(c, p)) {
        .unsupported => "the terminal does not support it",
        .unknown => "the terminal gave no answer, so support could not be determined",
        .supported, .verified => "it is available", // not reachable through `require`
    };
    // A multiplexer answers (and swallows) queries itself, so a "no" from
    // inside one says little about the terminal around it.
    const mux: []const u8 = switch (c.hints.multiplexer) {
        .none => "",
        .tmux => if (statusOf(c, p) == .unknown)
            " (running inside tmux: if the terminal outside supports it, add 'set -g allow-passthrough on' to tmux.conf)"
        else
            " (running inside tmux)",
        .screen => " (running inside GNU screen, which answers for the terminal and blocks graphics)",
    };
    return std.fmt.bufPrint(buf, "{s} is not available: {s}{s}; run 'detect' to see what this terminal supports", .{ p.title(), why, mux }) catch p.title();
}

/// Null if `p` may be used. Otherwise prints the diagnostic on standard error
/// and returns the exit status the command must return immediately.
pub fn require(ctx: cli.Context, c: *const caps.Capabilities, p: Protocol, options: Options) ?u8 {
    if (allowed(c, p, options)) return null;
    var buf: [512]u8 = undefined;
    safe_text.warn(ctx, "{s}", .{message(&buf, c, p)});
    return exit_unsupported_protocol;
}

test "policy for each status" {
    const t = std.testing;
    var c: caps.Capabilities = .{};
    c.graphics.kitty = .verified;
    c.graphics.sixel = .unsupported;
    c.graphics.iterm2 = .unknown;
    c.keyboard.kitty = .supported;
    try t.expect(allowed(&c, .kitty_graphics, .{}));
    try t.expect(allowed(&c, .kitty_keyboard, .{}));
    try t.expect(!allowed(&c, .sixel, .{}));
    try t.expect(!allowed(&c, .sixel, .{ .allow_unknown = true })); // unsupported is never overridden
    try t.expect(!allowed(&c, .iterm2_images, .{}));
    try t.expect(allowed(&c, .iterm2_images, .{ .allow_unknown = true }));
}

test "diagnostic names the protocol and the reason" {
    const t = std.testing;
    var c: caps.Capabilities = .{};
    c.graphics.sixel = .unsupported;
    var buf: [512]u8 = undefined;
    const m = message(&buf, &c, .sixel);
    try t.expect(std.mem.indexOf(u8, m, "Sixel graphics is not available") != null);
    try t.expect(std.mem.indexOf(u8, m, "does not support") != null);
    const u = message(&buf, &c, .kitty_graphics); // unknown
    try t.expect(std.mem.indexOf(u8, u, "no answer") != null);
    try t.expect(std.mem.indexOf(u8, u, "screen") == null);
    c.hints.multiplexer = .screen;
    try t.expect(std.mem.indexOf(u8, message(&buf, &c, .sixel), "GNU screen") != null);
    c.hints.multiplexer = .tmux;
    try t.expect(std.mem.indexOf(u8, message(&buf, &c, .kitty_graphics), "allow-passthrough") != null); // unknown
    try t.expect(std.mem.indexOf(u8, message(&buf, &c, .sixel), "allow-passthrough") == null); // unsupported
}
