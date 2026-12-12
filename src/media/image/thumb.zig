// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Thumbnails as the freedesktop.org Thumbnail Managing Standard keeps them,
//! so file managers and other programs reuse what we make and the other way
//! round: `$XDG_CACHE_HOME/thumbnails/<size>/<md5 of the file's URI>.png`,
//! with `Thumb::URI` and `Thumb::MTime` text chunks. Knows nothing about
//! terminals.

const std = @import("std");

pub const Size = enum {
    normal,
    large,
    x_large,
    xx_large,

    /// Longest side in pixels.
    pub fn pixels(s: Size) u32 {
        return switch (s) {
            .normal => 128,
            .large => 256,
            .x_large => 512,
            .xx_large => 1024,
        };
    }

    /// The directory name under `thumbnails/`.
    pub fn dir(s: Size) []const u8 {
        return switch (s) {
            .normal => "normal",
            .large => "large",
            .x_large => "x-large",
            .xx_large => "xx-large",
        };
    }

    pub fn parse(text: []const u8) ?Size {
        for ([_]Size{ .normal, .large, .x_large, .xx_large }) |v| {
            if (std.mem.eql(u8, text, v.dir())) return v;
        }
        return null;
    }
};

/// `file://` URI of the absolute path `path`, as the standard writes it:
/// every byte except letters, digits, `-._~!$&'()*+,:=@` and `/` is %XX
/// (upper-case hex): what GLib's `g_filename_to_uri` leaves, so the names of
/// the thumbnails match those of the file managers.
pub fn fileUri(gpa: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    for (path) |c| {
        const plain = std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '/' or std.mem.indexOfScalar(u8, "!$&'()*+,:=@", c) != null;
        if (plain) {
            try out.append(gpa, c);
        } else {
            const hex = "0123456789ABCDEF";
            try out.appendSlice(gpa, &.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
    return out.toOwnedSlice(gpa);
}

/// `<md5 of the URI in hex>.png`.
pub fn fileName(uri: []const u8) [36]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(uri, &digest, .{});
    var name: [36]u8 = undefined;
    const hex = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        name[i * 2] = hex[b >> 4];
        name[i * 2 + 1] = hex[b & 15];
    }
    @memcpy(name[32..], ".png");
    return name;
}

/// The thumbnail cache directory: `$XDG_CACHE_HOME/thumbnails`, else
/// `$HOME/.cache/thumbnails`. Null if neither variable is usable (set, and
/// an absolute path).
pub fn cacheDir(buf: []u8, xdg_cache_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_cache_home) |x| {
        if (x.len > 0 and x[0] == '/') return std.fmt.bufPrint(buf, "{s}/thumbnails", .{std.mem.trimEnd(u8, x, "/")}) catch null;
    }
    if (home) |h| {
        if (h.len > 0 and h[0] == '/') return std.fmt.bufPrint(buf, "{s}/.cache/thumbnails", .{std.mem.trimEnd(u8, h, "/")}) catch null;
    }
    return null;
}

/// Does the thumbnail's `Thumb::MTime` text say it was made from a file
/// last changed at `mtime` (seconds)? `png` is the thumbnail file's start
/// (text chunks come before the picture data, so a few KiB are enough).
pub fn isCurrent(png: []const u8, mtime: i64) bool {
    var want: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&want, "Thumb::MTime\x00{d}", .{mtime}) catch return false;
    const at = std.mem.indexOf(u8, png, text) orelse return false;
    // The value ends at the chunk's end: the next four bytes are its CRC,
    // so "123" must not match "1234": check the chunk length.
    var i: usize = 8; // after the signature
    while (i + 8 <= png.len) {
        const len = std.mem.readInt(u32, png[i..][0..4], .big);
        const kind = png[i + 4 ..][0..4];
        const body = i + 8;
        if (std.mem.eql(u8, kind, "tEXt") and at == body) return len == text.len;
        i = body + len + 4;
        if (i < body) return false;
    }
    return false;
}

test "fileUri encodes like the standard" {
    const t = std.testing;
    const u = try fileUri(t.allocator, "/home/a b/\u{e9}.png");
    defer t.allocator.free(u);
    try t.expectEqualStrings("file:///home/a%20b/%C3%A9.png", u);
}

test "fileUri leaves what GLib leaves, so the thumbnail names are shared" {
    const t = std.testing;
    const u = try fileUri(t.allocator, "/t (1)/it's,&+=@:!$*.png;x");
    defer t.allocator.free(u);
    try t.expectEqualStrings("file:///t%20(1)/it's,&+=@:!$*.png%3Bx", u);
}

test "fileName is the MD5 of the URI in hex plus .png" {
    const name = fileName("file:///home/jens/photo%20collection/holiday.jpg");
    try std.testing.expectEqual(@as(usize, 36), name.len);
    try std.testing.expectEqualStrings(".png", name[32..]);
    // A known MD5 of the empty string checks the hex digits.
    try std.testing.expectEqualStrings("d41d8cd98f00b204e9800998ecf8427e.png", &fileName(""));
}

test "sizes" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 256), Size.large.pixels());
    try t.expectEqual(Size.x_large, Size.parse("x-large").?);
    try t.expect(Size.parse("huge") == null);
}

test "cacheDir prefers XDG_CACHE_HOME and wants absolute paths" {
    const t = std.testing;
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("/c/thumbnails", cacheDir(&buf, "/c/", "/home/u").?);
    try t.expectEqualStrings("/home/u/.cache/thumbnails", cacheDir(&buf, null, "/home/u").?);
    try t.expectEqualStrings("/home/u/.cache/thumbnails", cacheDir(&buf, "relative", "/home/u").?);
    try t.expect(cacheDir(&buf, null, "home") == null);
    try t.expect(cacheDir(&buf, null, null) == null);
}

test "isCurrent compares the whole MTime value" {
    const t = std.testing;
    const png = @import("png_write.zig");
    const px = [_]u8{ 1, 2, 3, 255 };
    const file = try png.encode(t.allocator, &px, 1, 1, &.{
        .{ .key = "Thumb::URI", .value = "file:///x" },
        .{ .key = "Thumb::MTime", .value = "1234" },
    }, false);
    defer t.allocator.free(file);
    try t.expect(isCurrent(file, 1234));
    try t.expect(!isCurrent(file, 123));
    try t.expect(!isCurrent(file, 12345));
    try t.expect(!isCurrent("junk", 1));
}
