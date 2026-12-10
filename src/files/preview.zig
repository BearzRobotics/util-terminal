// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What there is to show of a file without opening it: some lines of text
//! and perhaps a picture. Knows nothing about terminals.
//!
//! Only regular files and directories are opened; reading a pipe or device
//! could block for ever. Images and PDFs are decoded in child processes by
//! the code used elsewhere here, and video frames come from ffmpeg.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const root = @import("../root.zig");
const media = root.media;
const listing = @import("listing.zig");

pub const Kind = enum { directory, image, pdf, audio, video, text, other, special };

const head_bytes = 64 * 1024;
/// Largest document read for a preview.
const max_pdf = 64 << 20;
const max_lines = 200;

fn hasExtension(name: []const u8, list: []const []const u8) bool {
    const ext = std.fs.path.extension(name);
    if (ext.len < 2) return false;
    for (list) |e| if (std.ascii.eqlIgnoreCase(ext[1..], e)) return true;
    return false;
}

const audio_extensions = [_][]const u8{ "mp3", "flac", "wav", "ogg", "oga", "opus", "m4a", "aac" };
const video_extensions = [_][]const u8{ "mp4", "mkv", "webm", "mov", "avi", "m4v", "mpg", "mpeg", "ogv", "ts", "wmv", "flv" };

/// What a regular file is, from its name and first bytes.
pub fn classify(name: []const u8, head: []const u8) Kind {
    if (std.mem.startsWith(u8, head, "%PDF-")) return .pdf;
    // A book is shown and opened as a document is.
    if (isBook(head)) return .pdf;
    if (hasExtension(name, &audio_extensions)) return .audio;
    // ".ts" is also TypeScript.
    if (hasExtension(name, &video_extensions) and !isText(head)) return .video;
    if (media.image.format.sniff(head)) |f| {
        // TGA and PCX have no real signature, so their names must agree.
        if ((f != .tga and f != .pcx) or hasExtension(name, &.{ "tga", "pcx" })) return .image;
    }
    return if (isText(head)) .text else .other;
}

/// An EPUB file names itself in its first entry.
fn isBook(head: []const u8) bool {
    return media.document.book.looksLike(head) and std.mem.indexOf(u8, head[0..@min(head.len, 128)], "application/epub+zip") != null;
}

/// No zero bytes, few other controls, and UTF-8 (but for a cut last
/// character).
pub fn isText(head: []const u8) bool {
    var controls: usize = 0;
    for (head) |c| {
        if (c == 0) return false;
        if (c < 0x20 and c != '\n' and c != '\r' and c != '\t' and c != 0x0c and c != 0x1b) controls += 1;
    }
    if (controls > head.len / 100) return false;
    var end = head.len;
    var back: usize = 0;
    while (back < 4 and end > 0) : (back += 1) {
        if (std.unicode.utf8ValidateSlice(head[0..end])) return true;
        end -= 1;
    }
    return head.len == 0;
}

/// The first bytes of a regular file, into `buf`; null if it cannot be read.
pub fn readHead(io: Io, path: []const u8, buf: []u8) ?[]const u8 {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    return buf[0 .. file.readPositionalAll(io, buf, 0) catch return null];
}

pub const Picture = struct { width: u32, height: u32, rgba: []const u8 };

pub const Preview = struct {
    kind: Kind = .other,
    lines: []const []const u8 = &.{},
    picture: ?Picture = null,
};

pub const Options = struct {
    /// The space for a picture, in pixels; 0 for no picture.
    width: u32 = 0,
    height: u32 = 0,
    hidden: bool = false,
};

const Lines = struct {
    arena: Allocator,
    list: std.ArrayList([]const u8) = .empty,

    fn add(l: *Lines, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        if (l.list.items.len == max_lines) return;
        try l.list.append(l.arena, try std.fmt.allocPrint(l.arena, fmt, args));
    }
};

/// Look at `path`. Everything returned is from `arena`.
pub fn make(gpa: Allocator, arena: Allocator, io: Io, path: []const u8, o: Options) Allocator.Error!Preview {
    var lines: Lines = .{ .arena = arena };
    var result: Preview = .{};
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch {
        try lines.add("(cannot be read)", .{});
        return .{ .lines = lines.list.items };
    };
    var size_buf: [16]u8 = undefined;
    const size = listing.sizeText(&size_buf, stat.size);

    if (stat.kind == .directory) {
        result.kind = .directory;
        if (listing.read(arena, io, path, .{ .hidden = o.hidden })) |found| {
            if (found.entries.len == 0) try lines.add("(empty)", .{});
            for (found.entries) |e| try lines.add("{s}{s}", .{ e.name, if (e.is_dir) "/" else "" });
        } else |e| try lines.add("(cannot be read: {s})", .{@import("ops.zig").describe(e)});
        result.lines = lines.list.items;
        return result;
    }
    if (stat.kind != .file) {
        result.kind = .special;
        try lines.add("a device, pipe or socket", .{});
        result.lines = lines.list.items;
        return result;
    }
    const head_buf = try arena.alloc(u8, head_bytes);
    const head = readHead(io, path, head_buf) orelse {
        try lines.add("(cannot be read)", .{});
        return .{ .lines = lines.list.items };
    };
    result.kind = classify(std.fs.path.basename(path), head);
    const wants_picture = o.width > 0 and o.height > 0;

    switch (result.kind) {
        .text => {
            var it = std.mem.splitScalar(u8, head, '\n');
            while (it.next()) |l| {
                if (lines.list.items.len == max_lines) break;
                try lines.list.append(arena, std.mem.trimEnd(u8, l[0..@min(l.len, 400)], "\r"));
            }
        },
        .image => {
            try lines.add("image, {s}", .{size});
            const loaded = media.image.load.fromFile(gpa, io, path) catch |e| {
                try lines.add("{s}", .{media.image.load.describe(e)});
                result.lines = lines.list.items;
                return result;
            };
            defer loaded.pixels.deinit(gpa);
            try lines.add("{s}, {d} x {d}", .{ loaded.format.name(), loaded.pixels.width, loaded.pixels.height });
            if (wants_picture) result.picture = try fit(gpa, arena, loaded.pixels, o);
        },
        .pdf => {
            try lines.add("{s}, {s}", .{ if (isBook(head)) "EPUB book" else "PDF document", size });
            try pdf(gpa, arena, io, path, o, &lines, &result);
        },
        .audio => {
            try lines.add("audio, {s}", .{size});
            try audio(gpa, arena, io, path, head, stat.size, o, &lines, &result);
        },
        .video => {
            try lines.add("video, {s}", .{size});
            try video(gpa, arena, io, path, o, &lines, &result);
        },
        .other => try lines.add("binary file, {s}", .{size}),
        .directory, .special => unreachable,
    }
    result.lines = lines.list.items;
    return result;
}

/// A copy of the pixels that fits the space given.
fn fit(gpa: Allocator, arena: Allocator, pixels: media.image.decode.Decoded, o: Options) Allocator.Error!?Picture {
    const w: u32 = @intCast(pixels.width);
    const h: u32 = @intCast(pixels.height);
    const size = media.image.scale.fit(w, h, o.width, o.height);
    if (size.width == w and size.height == h) return .{ .width = w, .height = h, .rgba = try arena.dupe(u8, pixels.rgba) };
    const small = media.image.scale.shrink(gpa, pixels.rgba, w, h, size.width, size.height) catch return null;
    defer gpa.free(small);
    return .{ .width = size.width, .height = size.height, .rgba = try arena.dupe(u8, small) };
}

fn pictureFrom(gpa: Allocator, arena: Allocator, bytes: []const u8, o: Options) Allocator.Error!?Picture {
    const loaded = media.image.load.fromBytes(gpa, bytes) catch return null;
    defer loaded.pixels.deinit(gpa);
    return fit(gpa, arena, loaded.pixels, o);
}

fn pdf(gpa: Allocator, arena: Allocator, io: Io, path: []const u8, o: Options, lines: *Lines, result: *Preview) Allocator.Error!void {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_pdf)) catch {
        return lines.add("(too large to preview)", .{});
    };
    defer gpa.free(bytes);
    const loaded = switch (try media.document.pages.load(gpa, arena, bytes, "")) {
        .loaded => |d| d,
        .needs_password => return lines.add("encrypted", .{}),
        .failed => |why| return lines.add("{s}", .{why}),
    };
    try lines.add("{d} pages", .{loaded.page_count});
    if (loaded.page_count == 0) return;
    if (o.width > 0 and o.height > 0) {
        if (try media.document.raster.page(gpa, bytes, "", 0, .{ .width = o.width, .height = o.height })) |p| {
            defer p.deinit(gpa);
            result.picture = .{ .width = p.width, .height = p.height, .rgba = try arena.dupe(u8, p.rgba) };
            return;
        }
    }
    const texts = try arena.alloc(?[]const u8, loaded.page_count);
    @memset(texts, null);
    media.document.pages.fetch(gpa, arena, bytes, "", 0, 1, texts) catch return;
    try lines.add("", .{});
    var it = std.mem.splitScalar(u8, texts[0] orelse "", '\n');
    while (it.next()) |l| {
        if (lines.list.items.len == max_lines) break;
        try lines.list.append(arena, l);
    }
}

fn audio(gpa: Allocator, arena: Allocator, io: Io, path: []const u8, head: []const u8, size: u64, o: Options, lines: *Lines, result: *Preview) Allocator.Error!void {
    // Tags and the cover are at the front, and can be large.
    var whole = head;
    var file = Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);
    const big = try arena.alloc(u8, @intCast(@min(size, 8 << 20)));
    whole = big[0 .. file.readPositionalAll(io, big, 0) catch return];
    if (try media.audio.info.read(arena, whole, &.{}, size)) |info| {
        try lines.add("{s}", .{info.codec});
        if (info.duration) |d| {
            const s: u64 = @intFromFloat(std.math.clamp(d, 0, 1e9));
            try lines.add("length   {d}:{d:0>2}{s}", .{ s / 60, s % 60, if (info.duration_estimated) " (about)" else "" });
        }
        inline for (.{ "title", "artist", "album", "date", "track", "genre" }) |field| {
            if (@field(info.tags, field)) |v| try lines.add("{s: <9}{s}", .{ field, v });
        }
    }
    if (o.width > 0 and o.height > 0) {
        if (try media.audio.cover.find(arena, whole)) |cover| result.picture = try pictureFrom(gpa, arena, cover.data, o);
    }
}

fn video(gpa: Allocator, arena: Allocator, io: Io, path: []const u8, o: Options, lines: *Lines, result: *Preview) Allocator.Error!void {
    var duration: f64 = 0;
    if (media.video.probe.run(arena, io, path)) |info| {
        if (info.duration) |d| {
            duration = std.math.clamp(d, 0, 1e9);
            const s: u64 = @intFromFloat(duration);
            try lines.add("length   {d}:{d:0>2}", .{ s / 60, s % 60 });
        }
        for (info.streams) |s| switch (s.kind) {
            .video => try lines.add("picture  {s} {d} x {d}", .{ s.codec orelse "?", s.width orelse 0, s.height orelse 0 }),
            .audio => try lines.add("sound    {s}", .{s.codec orelse "?"}),
            else => {},
        };
    } else |_| return lines.add("(needs ffprobe from FFmpeg)", .{});
    if (o.width > 0 and o.height > 0) {
        const png = media.video.frames.make(arena, io, path, .{ .at = duration / 10, .width = std.math.clamp(o.width, media.video.frames.min_width, 1280) }) catch return;
        result.picture = try pictureFrom(gpa, arena, png, o);
    }
}

test "what a file is" {
    const t = std.testing;
    try t.expectEqual(Kind.pdf, classify("x", "%PDF-1.7\n"));
    try t.expectEqual(Kind.audio, classify("a.MP3", "ID3\x04\x00"));
    try t.expectEqual(Kind.video, classify("a.mkv", "\x1a\x45\xdf\xa3\x00"));
    try t.expectEqual(Kind.text, classify("main.ts", "const a = 1;\n"));
    try t.expectEqual(Kind.image, classify("noext", media.image.format.png_signature));
    try t.expectEqual(Kind.text, classify("notes", "héllo\n"));
    try t.expectEqual(Kind.text, classify("cut", "h\xc3"));
    try t.expectEqual(Kind.text, classify("empty", ""));
    try t.expectEqual(Kind.other, classify("bin", "\x7fELF\x02\x01\x00"));
    // A TGA header is too weak to go by without the name.
    const tga = [_]u8{ 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 4, 0, 24, 0 };
    try t.expectEqual(Kind.image, classify("a.tga", &tga));
    try t.expect(classify("x", &tga) != .image);
}
