// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The ffmpeg command for an audio conversion.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Format = enum {
    mp3,
    m4a,
    ogg,
    opus,
    flac,
    wav,

    pub fn lossless(f: Format) bool {
        return f == .flac or f == .wav;
    }

    /// Whether ffmpeg can put a cover picture into this container.
    fn holdsCover(f: Format) bool {
        return f == .mp3 or f == .m4a or f == .flac;
    }
};

pub const Options = struct {
    format: Format,
    /// Kilobits a second; the lossy formats only.
    bitrate: ?u32 = null,
    /// Samples a second.
    rate: ?u32 = null,
    channels: ?u8 = null,
    start: f64 = 0,
    duration: ?f64 = null,
    /// Bits in a sample of the input, if known: a WAV result keeps more
    /// than 16.
    bits: ?u32 = null,
};

/// `input` and `output` are `file:` names, so that neither can be taken for
/// an option or another protocol. The output must not exist.
pub fn argv(arena: Allocator, input: []const u8, output: []const u8, o: Options) Allocator.Error![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "ffmpeg", "-v", "error", "-nostdin", "-n", "-nostats", "-progress", "pipe:2", "-protocol_whitelist", "file" });
    if (o.start > 0) try a.appendSlice(arena, &.{ "-ss", try std.fmt.allocPrint(arena, "{d:.3}", .{o.start}) });
    try a.appendSlice(arena, &.{ "-i", input });
    if (o.duration) |d| try a.appendSlice(arena, &.{ "-t", try std.fmt.allocPrint(arena, "{d:.3}", .{d}) });

    // The first sound track, and the cover picture where one can be kept.
    // Real video is left behind.
    try a.appendSlice(arena, &.{ "-map", "0:a:0" });
    if (o.format.holdsCover())
        try a.appendSlice(arena, &.{ "-map", "0:disp:attached_pic?", "-c:v", "copy", "-disposition:v", "attached_pic" });
    // Tags of the file, and of the track, where Ogg keeps them.
    try a.appendSlice(arena, &.{ "-map_metadata", "0", "-map_metadata", "0:s:a:0" });

    const kbit = if (o.bitrate) |b| try std.fmt.allocPrint(arena, "{d}k", .{b}) else null;
    switch (o.format) {
        .mp3 => {
            try a.appendSlice(arena, &.{ "-c:a", "libmp3lame" });
            try a.appendSlice(arena, if (kbit) |k| &.{ "-b:a", k } else &.{ "-q:a", "2" });
        },
        .m4a => try a.appendSlice(arena, &.{ "-c:a", "aac", "-b:a", kbit orelse "192k", "-movflags", "+faststart" }),
        .ogg => {
            try a.appendSlice(arena, &.{ "-c:a", "libvorbis" });
            try a.appendSlice(arena, if (kbit) |k| &.{ "-b:a", k } else &.{ "-q:a", "5" });
        },
        .opus => try a.appendSlice(arena, &.{ "-c:a", "libopus", "-b:a", kbit orelse "128k" }),
        .flac => try a.appendSlice(arena, &.{ "-c:a", "flac" }),
        .wav => try a.appendSlice(arena, &.{ "-c:a", if ((o.bits orelse 16) > 16) "pcm_s24le" else "pcm_s16le" }),
    }
    if (o.rate) |r| try a.appendSlice(arena, &.{ "-ar", try std.fmt.allocPrint(arena, "{d}", .{r}) });
    if (o.channels) |c| try a.appendSlice(arena, &.{ "-ac", try std.fmt.allocPrint(arena, "{d}", .{c}) });
    try a.append(arena, output);
    return a.items;
}

/// The argument that follows `option`.
fn after(args: []const []const u8, option: []const u8) []const u8 {
    for (args[0 .. args.len - 1], 0..) |a, i| if (std.mem.eql(u8, a, option)) return args[i + 1];
    return "";
}

fn has(args: []const []const u8, word: []const u8) bool {
    for (args) |a| if (std.mem.eql(u8, a, word)) return true;
    return false;
}

test "the command keeps tags, and a cover only where it fits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const mp3 = try argv(arena.allocator(), "file:a.flac", "file:b.mp3", .{ .format = .mp3 });
    try t.expect(has(mp3, "0:disp:attached_pic?") and has(mp3, "0:s:a:0") and has(mp3, "-q:a") and has(mp3, "-n"));
    const opus = try argv(arena.allocator(), "file:a", "file:b", .{ .format = .opus, .bitrate = 64, .channels = 1 });
    try t.expect(!has(opus, "0:disp:attached_pic?") and has(opus, "64k") and has(opus, "-ac"));
    const wav = try argv(arena.allocator(), "file:a", "file:b", .{ .format = .wav, .bits = 24 });
    try t.expect(has(wav, "pcm_s24le"));
}

test "every format has its encoder, and reads only files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const codec = [_]struct { Format, []const u8 }{ .{ .mp3, "libmp3lame" }, .{ .m4a, "aac" }, .{ .ogg, "libvorbis" }, .{ .opus, "libopus" }, .{ .flac, "flac" }, .{ .wav, "pcm_s16le" } };
    for (codec) |c| {
        const a = try argv(arena.allocator(), "file:in", "file:out", .{ .format = c[0], .start = 1.5, .rate = 22050 });
        try t.expectEqualStrings("file", after(a, "-protocol_whitelist"));
        try t.expectEqualStrings("-ss", a[10]);
        try t.expectEqualStrings("file:in", after(a, "-i"));
        try t.expectEqualStrings(c[1], after(a, "-c:a"));
        try t.expectEqualStrings("22050", after(a, "-ar"));
        try t.expectEqualStrings("file:out", a[a.len - 1]);
    }
}
