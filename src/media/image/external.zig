// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The images our own decoder cannot read (WebP, interlaced PNG, CMYK JPEG),
//! decoded by ffmpeg in a process of its own, when it is installed (decision
//! 0007). Animated WebP is not read by ffmpeg either.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const format = @import("format.zig");
const decode = @import("decode.zig");
const stop = @import("../stop.zig").stop;

/// The picture, or `error.Unsupported` if ffmpeg is missing, refuses it or
/// reports any error.
pub fn run(gpa: std.mem.Allocator, io: Io, bytes: []const u8) decode.Error!decode.Decoded {
    // Naming the reader keeps ffmpeg from guessing at what else it might be.
    const demuxer: []const u8 = switch (format.sniff(bytes) orelse return error.Unsupported) {
        .webp => "webp_pipe",
        .png => "png_pipe",
        .jpeg => "jpeg_pipe",
        else => return error.Unsupported,
    };
    // The file goes in as a file in memory, so nothing is written to disk and
    // there is no pipe to feed while reading the other.
    const made = linux.memfd_create("image", 1); // MFD_CLOEXEC
    if (linux.errno(made) != .SUCCESS) return error.Unsupported;
    const file: Io.File = .{ .handle = @intCast(made), .flags = .{ .nonblocking = false } };
    defer _ = linux.close(file.handle);
    var done: usize = 0;
    while (done < bytes.len) {
        const n = linux.pwrite(file.handle, bytes[done..].ptr, bytes.len - done, @intCast(done));
        if (linux.errno(n) != .SUCCESS or n == 0) return error.Unsupported;
        done += n;
    }

    var max_text: [16]u8 = undefined;
    const max = std.fmt.bufPrint(&max_text, "{d}", .{decode.max_pixels}) catch unreachable;
    var child = std.process.spawn(io, .{
        .argv = &.{
            "ffmpeg", "-v",          "error",    "-xerror",       "-protocol_whitelist", "pipe", "-max_pixels", max,
            // The EXIF turn is applied by our own code, once.
            "-noautorotate",         "-f",       demuxer,         "-i",                  "pipe:0",
            "-frames:v",             "1",        "-pix_fmt",      "rgba",                "-c:v", "pam",         "-f",
            "image2pipe",            "pipe:1",
        },
        .stdin = .{ .file = file },
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return error.Unsupported;
    defer stop(&child, io);
    var buf: [65536]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const out = reader.interface.allocRemaining(gpa, .limited(decode.max_pixels * 4 + 256)) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooBig,
        error.ReadFailed => error.Unsupported,
    };
    defer gpa.free(out);
    const term = child.wait(io) catch return error.Unsupported;
    if (term != .exited or term.exited != 0) return error.Unsupported;
    return pam(gpa, out);
}

/// An 8-bit RGBA PAM file, as ffmpeg writes it.
fn pam(gpa: std.mem.Allocator, data: []const u8) decode.Error!decode.Decoded {
    const mark = "ENDHDR\n";
    const end = std.mem.indexOf(u8, data[0..@min(data.len, 256)], mark) orelse return error.Unsupported;
    var width: usize = 0;
    var height: usize = 0;
    var depth: usize = 0;
    var words = std.mem.tokenizeAny(u8, data[0..end], " \n");
    while (words.next()) |word| {
        const field: *usize = if (std.mem.eql(u8, word, "WIDTH")) &width else if (std.mem.eql(u8, word, "HEIGHT")) &height else if (std.mem.eql(u8, word, "DEPTH")) &depth else continue;
        field.* = std.fmt.parseInt(usize, words.next() orelse return error.Unsupported, 10) catch return error.Unsupported;
    }
    const pixels = std.math.mul(usize, width, height) catch return error.TooBig;
    if (pixels == 0 or pixels > decode.max_pixels) return error.TooBig;
    const body = data[end + mark.len ..];
    if (depth != 4 or body.len < pixels * 4) return error.Unsupported;
    return .{ .width = width, .height = height, .rgba = try gpa.dupe(u8, body[0 .. pixels * 4]) };
}

test "a PAM picture must hold the pixels it claims" {
    const t = std.testing;
    const header = "P7\nWIDTH 1\nHEIGHT 1\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n";
    const d = try pam(t.allocator, header ++ "abcd");
    defer d.deinit(t.allocator);
    try t.expectEqualStrings("abcd", d.rgba);
    try t.expectError(error.Unsupported, pam(t.allocator, header ++ "abc"));
}
