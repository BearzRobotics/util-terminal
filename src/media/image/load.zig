// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Reading an image file into upright 8-bit RGBA pixels: sniff the format,
//! decode (in the child process, see decode.zig), and turn the picture the
//! way its EXIF orientation says. Knows nothing about terminals.

const std = @import("std");
const Io = std.Io;
const format = @import("format.zig");
const decode = @import("decode.zig");
const exif = @import("exif.zig");
const orient = @import("orient.zig");

pub const max_file_bytes = 64 * 1024 * 1024;

pub const Error = error{ NotFound, Unreadable, FileTooBig, NotAnImage, Unsupported, TooBig, OutOfMemory };

pub const Loaded = struct {
    format: format.Format,
    /// Size of the file in bytes.
    file_size: u64,
    pixels: decode.Decoded,
};

pub fn fromFile(gpa: std.mem.Allocator, io: Io, path: []const u8) Error!Loaded {
    const data = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |e| return switch (e) {
        error.FileNotFound => error.NotFound,
        error.StreamTooLong => error.FileTooBig,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
    defer gpa.free(data);
    return fromBytes(gpa, data);
}

pub fn fromBytes(gpa: std.mem.Allocator, data: []const u8) Error!Loaded {
    const fmt = format.sniff(data) orelse return error.NotAnImage;
    const raw = decode.decode(gpa, data) catch |e| return switch (e) {
        error.Unsupported => error.Unsupported,
        error.TooBig => error.TooBig,
        error.OutOfMemory => error.OutOfMemory,
    };
    const turn = if (exif.read(data, fmt)) |x| x.orientation else null;
    const upright = orient.apply(gpa, raw, turn) catch {
        raw.deinit(gpa);
        return error.OutOfMemory;
    };
    return .{ .format = fmt, .file_size = data.len, .pixels = upright };
}

/// A line for a warning: what went wrong with `path`.
pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.NotFound => "no such file",
        error.Unreadable => "cannot be read",
        error.FileTooBig => "larger than 64 MiB",
        error.NotAnImage => "not a recognised image format",
        error.Unsupported => "cannot be decoded (damaged, or a variant this build does not read)",
        error.TooBig => "has more than 100 megapixels",
        error.OutOfMemory => "out of memory",
    };
}

test "fromBytes refuses what is not an image" {
    try std.testing.expectError(error.NotAnImage, fromBytes(std.testing.allocator, "hello world, not a picture"));
}
