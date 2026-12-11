// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What the document commands share: reading a file, the password, and
//! turning the outcome of a parsing child into a message.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const isolate = @import("isolate.zig");

/// Largest document read (it is held in memory whole).
pub const max_bytes = 512 << 20;

// Exit codes of a parsing child. 0 and 1 are the command's own.
pub const not_pdf: u8 = 20;
pub const needs_password: u8 = 21;
pub const unsupported_encryption: u8 = 22;
pub const out_of_memory: u8 = 23;
pub const unreadable: u8 = 24;

pub fn code(e: anyerror) u8 {
    return switch (e) {
        error.NotPdf => not_pdf,
        error.PasswordRequired => needs_password,
        error.UnsupportedEncryption => unsupported_encryption,
        error.OutOfMemory, error.WriteFailed => out_of_memory,
        else => unreadable,
    };
}

/// Whether the child did its work; if not, say why.
pub fn succeeded(ctx: cli.Context, path: []const u8, status: isolate.Status) bool {
    const why: []const u8 = switch (status) {
        .exited => |c| switch (c) {
            not_pdf => "not a PDF or EPUB file",
            needs_password => "encrypted: give the password with --password or --password-file",
            unsupported_encryption => "encrypted in a way that is not supported",
            out_of_memory => "out of memory",
            unreadable => "damaged or too complex to read",
            else => return true,
        },
        .crashed => "could not be parsed (the parser stopped)",
        .too_much_output => "produced too much output",
    };
    safe_text.warn(ctx, "{s}: {s}", .{ path, why });
    return false;
}

/// The whole of `path` ('-' is standard input) from `ctx.gpa`; null after a
/// diagnostic.
pub fn read(ctx: cli.Context, path: []const u8) ?[]u8 {
    const result = if (std.mem.eql(u8, path, "-")) blk: {
        var buf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(ctx.io, &buf);
        break :blk r.interface.allocRemaining(ctx.gpa, .limited(max_bytes));
    } else Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(max_bytes));
    return result catch |e| {
        switch (e) {
            error.FileNotFound => safe_text.warn(ctx, "{s}: no such file", .{path}),
            error.StreamTooLong => safe_text.warn(ctx, "{s}: larger than {d} MiB", .{ path, max_bytes >> 20 }),
            else => safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) }),
        }
        return null;
    };
}

pub const Password = struct {
    text: []const u8 = "",
    buf: [512]u8 = undefined,

    pub fn get(p: *const Password) []const u8 {
        return p.text;
    }

    /// Take the first line of `path`; false after a diagnostic.
    pub fn fromFile(p: *Password, ctx: cli.Context, path: []const u8) bool {
        const got = Io.Dir.cwd().readFile(ctx.io, path, &p.buf) catch |e| {
            safe_text.warn(ctx, "{s}: cannot read: {s}", .{ path, @errorName(e) });
            return false;
        };
        const end = std.mem.indexOfAny(u8, got, "\r\n") orelse got.len;
        p.text = got[0..end];
        return true;
    }
};
