// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Video and audio file metadata, read by running ffprobe (decision 0007).
//! Knows nothing about terminals. ffprobe is a separate program run as a
//! child process: it parses untrusted files, so none of that happens here.
//!
//! The JSON it writes is read defensively: unknown fields are ignored, every
//! value may be missing, and numbers that ffprobe writes as text are parsed
//! and checked.

const std = @import("std");
const pipeline = @import("../../pipeline.zig");
const Io = std.Io;
const json = @import("util_core").json;
const meta = @import("../meta.zig");

pub const Kind = enum { video, audio, subtitle, data, attachment, other };

pub const Stream = struct {
    index: u32,
    kind: Kind,
    codec: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    /// Frames per second.
    fps: ?f64 = null,
    pix_fmt: ?[]const u8 = null,
    sample_rate: ?u32 = null,
    channels: ?u32 = null,
    channel_layout: ?[]const u8 = null,
    bit_rate: ?u64 = null,
    /// Seconds, when the stream says it (often only the container does).
    duration: ?f64 = null,
    language: ?[]const u8 = null,
    title: ?[]const u8 = null,
    /// Degrees the picture is turned when shown, from the display matrix.
    rotation: i32 = 0,
    /// Shape of one pixel, width to height; 1:1 unless the file says.
    pixel_width: u32 = 1,
    pixel_height: u32 = 1,

    /// The size the picture is meant to be shown at: pixels made square, then
    /// turned. Null without a coded size.
    pub fn shownSize(s: Stream) ?struct { width: u32, height: u32 } {
        var w: u64 = s.width orelse return null;
        const h: u64 = s.height orelse return null;
        w = std.math.clamp(w * s.pixel_width / @max(1, s.pixel_height), 1, 1 << 20);
        const quarter = @mod(s.rotation, 180) != 0;
        return .{ .width = @intCast(if (quarter) h else w), .height = @intCast(if (quarter) w else h) };
    }
};

pub const Chapter = struct {
    start: f64,
    end: f64,
    title: ?[]const u8 = null,
};

pub const Tag = struct { key: []const u8, value: []const u8 };

pub const Probe = struct {
    format: []const u8,
    format_long: ?[]const u8 = null,
    /// Seconds.
    duration: ?f64 = null,
    size: ?u64 = null,
    bit_rate: ?u64 = null,
    streams: []const Stream = &.{},
    chapters: []const Chapter = &.{},
    tags: []const Tag = &.{},
    /// Every tag of the container, of each stream and of each chapter (groups
    /// "format", "stream0", "chapter0", ...), for `--all` and `--meta`.
    entries: []const meta.Entry = &.{},

    pub fn count(p: Probe, kind: Kind) usize {
        var n: usize = 0;
        for (p.streams) |s| {
            if (s.kind == kind) n += 1;
        }
        return n;
    }
};

// ---- reading ffprobe's JSON ----

const Tags = std.json.ArrayHashMap([]const u8);

const RawStream = struct {
    index: ?u32 = null,
    codec_name: ?[]const u8 = null,
    codec_type: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    pix_fmt: ?[]const u8 = null,
    r_frame_rate: ?[]const u8 = null,
    avg_frame_rate: ?[]const u8 = null,
    sample_rate: ?[]const u8 = null,
    channels: ?u32 = null,
    channel_layout: ?[]const u8 = null,
    bit_rate: ?[]const u8 = null,
    duration: ?[]const u8 = null,
    tags: ?Tags = null,
    sample_aspect_ratio: ?[]const u8 = null,
    disposition: ?struct { attached_pic: ?u8 = null } = null,
    side_data_list: ?[]const struct { rotation: ?f64 = null } = null,
};

const RawChapter = struct {
    start_time: ?[]const u8 = null,
    end_time: ?[]const u8 = null,
    tags: ?Tags = null,
};

const RawFormat = struct {
    format_name: ?[]const u8 = null,
    format_long_name: ?[]const u8 = null,
    duration: ?[]const u8 = null,
    size: ?[]const u8 = null,
    bit_rate: ?[]const u8 = null,
    tags: ?Tags = null,
};

const Raw = struct {
    format: ?RawFormat = null,
    streams: ?[]RawStream = null,
    chapters: ?[]RawChapter = null,
};

pub const ParseError = error{ InvalidProbe, OutOfMemory };

fn float(s: ?[]const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, s orelse return null) catch return null;
    return if (std.math.isFinite(v) and v >= 0) v else null;
}

fn uint(comptime T: type, s: ?[]const u8) ?T {
    return std.fmt.parseInt(T, s orelse return null, 10) catch null;
}

/// "30000/1001" or "25" as frames per second; null for "0/0" and the like.
fn rate(s: ?[]const u8) ?f64 {
    const text = s orelse return null;
    if (std.mem.indexOfScalar(u8, text, '/')) |slash| {
        const n = float(text[0..slash]) orelse return null;
        const d = float(text[slash + 1 ..]) orelse return null;
        if (d == 0 or n == 0) return null;
        return n / d;
    }
    const v = float(text) orelse return null;
    return if (v == 0) null else v;
}

fn tag(t: ?Tags, key: []const u8) ?[]const u8 {
    const map = t orelse return null;
    for (map.map.keys(), map.map.values()) |k, v| {
        if (std.ascii.eqlIgnoreCase(k, key)) return v;
    }
    return null;
}

fn kindOf(s: ?[]const u8) Kind {
    const t = s orelse return .other;
    inline for (.{ "video", "audio", "subtitle", "data", "attachment" }) |name| {
        if (std.mem.eql(u8, t, name)) return @field(Kind, name);
    }
    return .other;
}

/// Parse the output of `ffprobe -print_format json -show_format
/// -show_streams -show_chapters`. Everything in the result belongs to `arena`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) ParseError!Probe {
    const raw = std.json.parseFromSliceLeaky(Raw, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProbe,
    };
    const f = raw.format orelse return error.InvalidProbe;
    const raw_streams = raw.streams orelse &[_]RawStream{};
    const streams = try arena.alloc(Stream, raw_streams.len);
    for (raw_streams, streams, 0..) |r, *s, i| {
        s.* = .{
            .index = r.index orelse @intCast(i),
            .kind = kindOf(r.codec_type),
            .codec = r.codec_name,
            .profile = r.profile,
            .width = r.width,
            .height = r.height,
            .fps = rate(r.avg_frame_rate) orelse rate(r.r_frame_rate),
            .pix_fmt = r.pix_fmt,
            .sample_rate = uint(u32, r.sample_rate),
            .channels = r.channels,
            .channel_layout = r.channel_layout,
            .bit_rate = uint(u64, r.bit_rate),
            .duration = float(r.duration),
            .language = tag(r.tags, "language"),
            .title = tag(r.tags, "title"),
        };
        // A cover picture in a music file is not a video.
        if (s.kind == .video) if (r.disposition) |d| if ((d.attached_pic orelse 0) != 0) {
            s.kind = .attachment;
            s.fps = null;
        };
        if (r.sample_aspect_ratio) |text| if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
            const w = uint(u32, text[0..colon]) orelse 0;
            const h = uint(u32, text[colon + 1 ..]) orelse 0;
            if (w > 0 and h > 0 and w <= 10_000 and h <= 10_000) {
                s.pixel_width = w;
                s.pixel_height = h;
            }
        };
        for (r.side_data_list orelse &.{}) |side| if (side.rotation) |deg| {
            if (std.math.isFinite(deg) and @abs(deg) <= 360) s.rotation = @intFromFloat(@round(deg));
        };
    }
    const raw_chapters = raw.chapters orelse &[_]RawChapter{};
    const chapters = try arena.alloc(Chapter, raw_chapters.len);
    for (raw_chapters, chapters) |r, *c| {
        c.* = .{ .start = float(r.start_time) orelse 0, .end = float(r.end_time) orelse 0, .title = tag(r.tags, "title") };
    }
    var tags: std.ArrayList(Tag) = .empty;
    if (f.tags) |t| {
        for (t.map.keys(), t.map.values()) |k, v| try tags.append(arena, .{ .key = k, .value = v });
    }
    var list = meta.List.init(arena);
    if (f.tags) |t| for (t.map.keys(), t.map.values()) |k, v| try list.add("format", k, v);
    for (raw_streams, 0..) |r, i| if (r.tags) |t| {
        const group = try std.fmt.allocPrint(arena, "stream{d}", .{r.index orelse @as(u32, @intCast(i))});
        for (t.map.keys(), t.map.values()) |k, v| try list.add(group, k, v);
    };
    for (raw_chapters, 0..) |r, i| if (r.tags) |t| {
        const group = try std.fmt.allocPrint(arena, "chapter{d}", .{i});
        for (t.map.keys(), t.map.values()) |k, v| try list.add(group, k, v);
    };
    return .{
        .entries = list.items.items,
        .format = f.format_name orelse return error.InvalidProbe,
        .format_long = f.format_long_name,
        .duration = float(f.duration),
        .size = uint(u64, f.size),
        .bit_rate = uint(u64, f.bit_rate),
        .streams = streams,
        .chapters = chapters,
        .tags = tags.items,
    };
}

// ---- running ffprobe ----

pub const RunError = error{ NotInstalled, Failed, Timeout, TooMuchOutput, InvalidProbe, OutOfMemory };

/// Largest ffprobe output accepted.
pub const max_output = 4 * 1024 * 1024;
/// Longest ffprobe may take.
pub const timeout_seconds = 60;

/// The argument list for probing `path`. The path is given as a `file:` URL
/// and only the file protocol is allowed, so a name such as `http://...` or
/// `concat:...` is read as a file name and nothing else; being an argument of
/// `-i`, a name starting with `-` is not taken for an option either.
pub fn argv(buf: *[16][]const u8, path_arg: []const u8) []const []const u8 {
    const fixed = [_][]const u8{
        "ffprobe",       "-v",             "error",
        "-print_format", "json",           "-show_format",
        "-show_streams", "-show_chapters", "-protocol_whitelist",
        "file",          "-i",
    };
    @memcpy(buf[0..fixed.len], &fixed);
    buf[fixed.len] = path_arg;
    return buf[0 .. fixed.len + 1];
}

/// Probe `path`; the result belongs to `arena`.
pub fn run(arena: std.mem.Allocator, io: Io, path: []const u8) RunError!Probe {
    const url = try std.fmt.allocPrint(arena, "file:{s}", .{path});
    var buf: [16][]const u8 = undefined;
    const res = std.process.run(arena, io, .{
        .argv = argv(&buf, url),
        .stdout_limit = .limited(max_output),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_seconds), .clock = .awake } },
    }) catch |e| return switch (e) {
        error.FileNotFound => error.NotInstalled,
        error.StreamTooLong => error.TooMuchOutput,
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
    switch (res.term) {
        .exited => |code| if (code != 0) return error.Failed,
        else => return error.Failed,
    }
    return parse(arena, res.stdout);
}

// ---- reading our own JSON (as `writeJson` writes it) ----

const JsonStream = struct {
    index: u32,
    type: []const u8,
    codec: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    fps: ?f64 = null,
    pix_fmt: ?[]const u8 = null,
    sample_rate: ?u32 = null,
    channels: ?u32 = null,
    channel_layout: ?[]const u8 = null,
    bit_rate: ?u64 = null,
    language: ?[]const u8 = null,
    title: ?[]const u8 = null,
};

const JsonFile = struct {
    file: []const u8,
    format: []const u8,
    format_long: ?[]const u8 = null,
    duration: ?f64 = null,
    size: ?u64 = null,
    bit_rate: ?u64 = null,
    streams: []JsonStream = &.{},
    chapters: []Chapter = &.{},
    tags: Tags = .{},
};

pub const File = struct { path: []const u8, probe: Probe };

/// Parse the array `vinfo --json` (or `vgrep --json`) writes. Unknown fields
/// are ignored. Everything in the result belongs to `arena`.
pub fn parseJson(arena: std.mem.Allocator, bytes: []const u8) ParseError![]File {
    const items = std.json.parseFromSliceLeaky([]JsonFile, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProbe,
    };
    const out = try arena.alloc(File, items.len);
    for (items, out) |j, *f| {
        const streams = try arena.alloc(Stream, j.streams.len);
        for (j.streams, streams) |js, *s| {
            s.* = .{
                .index = js.index,
                .kind = kindOf(js.type),
                .codec = js.codec,
                .profile = js.profile,
                .width = js.width,
                .height = js.height,
                .fps = js.fps,
                .pix_fmt = js.pix_fmt,
                .sample_rate = js.sample_rate,
                .channels = js.channels,
                .channel_layout = js.channel_layout,
                .bit_rate = js.bit_rate,
                .language = js.language,
                .title = js.title,
            };
        }
        var tags: std.ArrayList(Tag) = .empty;
        for (j.tags.map.keys(), j.tags.map.values()) |k, v| try tags.append(arena, .{ .key = k, .value = v });
        f.* = .{ .path = j.file, .probe = .{
            .format = j.format,
            .format_long = j.format_long,
            .duration = j.duration,
            .size = j.size,
            .bit_rate = j.bit_rate,
            .streams = streams,
            .chapters = j.chapters,
            .tags = tags.items,
        } };
    }
    return out;
}

// ---- output ----

pub const writeSafe = @import("../document/text.zig").writeSafe;

fn optNum(w: *Io.Writer, v: anytype) Io.Writer.Error!void {
    if (v) |n| try w.print("{d}", .{n}) else try w.writeAll("null");
}

fn optFloat(w: *Io.Writer, v: ?f64) Io.Writer.Error!void {
    if (v) |n| try w.print("{d:.3}", .{n}) else try w.writeAll("null");
}

pub fn kindName(k: Kind) []const u8 {
    return @tagName(k);
}

pub fn writeJson(w: *Io.Writer, path: []const u8, p: Probe) Io.Writer.Error!void {
    return writeJsonWith(w, path, p, false);
}

/// With `all`, every metadata entry as well, under "metadata".
pub fn writeJsonWith(w: *Io.Writer, path: []const u8, p: Probe, all: bool) Io.Writer.Error!void {
    try w.writeAll("{\"file\":");
    try json.writeString(w, path);
    try w.writeByte(',');
    try pipeline.writePath(w, path);
    try w.writeAll(",\"format\":");
    try json.writeString(w, p.format);
    try w.writeAll(",\"format_long\":");
    try json.writeOptString(w, p.format_long);
    try w.writeAll(",\"duration\":");
    try optFloat(w, p.duration);
    try w.writeAll(",\"size\":");
    try optNum(w, p.size);
    try w.writeAll(",\"bit_rate\":");
    try optNum(w, p.bit_rate);
    try w.writeAll(",\"streams\":[");
    for (p.streams, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"index\":{d},\"type\":\"{s}\",\"codec\":", .{ s.index, kindName(s.kind) });
        try json.writeOptString(w, s.codec);
        try w.writeAll(",\"profile\":");
        try json.writeOptString(w, s.profile);
        try w.writeAll(",\"width\":");
        try optNum(w, s.width);
        try w.writeAll(",\"height\":");
        try optNum(w, s.height);
        try w.writeAll(",\"fps\":");
        try optFloat(w, s.fps);
        try w.writeAll(",\"pix_fmt\":");
        try json.writeOptString(w, s.pix_fmt);
        try w.writeAll(",\"sample_rate\":");
        try optNum(w, s.sample_rate);
        try w.writeAll(",\"channels\":");
        try optNum(w, s.channels);
        try w.writeAll(",\"channel_layout\":");
        try json.writeOptString(w, s.channel_layout);
        try w.writeAll(",\"bit_rate\":");
        try optNum(w, s.bit_rate);
        try w.writeAll(",\"language\":");
        try json.writeOptString(w, s.language);
        try w.writeAll(",\"title\":");
        try json.writeOptString(w, s.title);
        try w.writeByte('}');
    }
    try w.writeAll("],\"chapters\":[");
    for (p.chapters, 0..) |c, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"start\":{d:.3},\"end\":{d:.3},\"title\":", .{ c.start, c.end });
        try json.writeOptString(w, c.title);
        try w.writeByte('}');
    }
    try w.writeAll("],\"tags\":{");
    for (p.tags, 0..) |t, i| {
        if (i > 0) try w.writeByte(',');
        try json.writeString(w, t.key);
        try w.writeByte(':');
        try json.writeString(w, t.value);
    }
    try w.writeByte('}');
    if (all) {
        try w.writeAll(",\"metadata\":");
        try meta.writeJson(w, p.entries);
    }
    try w.writeByte('}');
}

/// h:mm:ss.cc
fn writeClock(w: *Io.Writer, seconds: f64) Io.Writer.Error!void {
    const total_cs: u64 = @intFromFloat(@min(seconds * 100 + 0.5, 1e15));
    const cs = total_cs % 100;
    const secs = total_cs / 100;
    try w.print("{d}:{d:0>2}:{d:0>2}.{d:0>2}", .{ secs / 3600, (secs / 60) % 60, secs % 60, cs });
}

fn writeRate(w: *Io.Writer, bits: u64) Io.Writer.Error!void {
    if (bits >= 1_000_000) {
        try w.print("{d:.1} Mb/s", .{@as(f64, @floatFromInt(bits)) / 1e6});
    } else try w.print("{d} kb/s", .{(bits + 500) / 1000});
}

pub fn writeText(w: *Io.Writer, path: []const u8, p: Probe) Io.Writer.Error!void {
    return writeTextWith(w, path, p, false);
}

pub fn writeTextWith(w: *Io.Writer, path: []const u8, p: Probe, all: bool) Io.Writer.Error!void {
    try w.writeAll("file:        ");
    try writeSafe(w, path);
    try w.writeAll("\ncontainer:   ");
    try writeSafe(w, p.format);
    if (p.format_long) |l| {
        try w.writeAll(" (");
        try writeSafe(w, l);
        try w.writeByte(')');
    }
    try w.writeByte('\n');
    if (p.duration) |d| {
        try w.writeAll("duration:    ");
        try writeClock(w, d);
        try w.writeByte('\n');
    }
    if (p.size) |s| try w.print("file size:   {d} bytes\n", .{s});
    if (p.bit_rate) |b| {
        try w.writeAll("bit rate:    ");
        try writeRate(w, b);
        try w.writeByte('\n');
    }
    for (p.streams) |s| {
        try w.print("{s} #{d}:", .{ kindName(s.kind), s.index });
        try w.writeByte(' ');
        try writeSafe(w, s.codec orelse "unknown");
        if (s.profile) |pr| {
            try w.writeAll(" (");
            try writeSafe(w, pr);
            try w.writeByte(')');
        }
        if (s.width != null and s.height != null) try w.print(", {d}x{d}", .{ s.width.?, s.height.? });
        if (s.fps) |f| try w.print(", {d:.2} fps", .{f});
        if (s.pix_fmt) |f| {
            try w.writeAll(", ");
            try writeSafe(w, f);
        }
        if (s.sample_rate) |r| try w.print(", {d} Hz", .{r});
        if (s.channel_layout) |l| {
            try w.writeAll(", ");
            try writeSafe(w, l);
        } else if (s.channels) |c| try w.print(", {d} ch", .{c});
        if (s.bit_rate) |b| {
            try w.writeAll(", ");
            try writeRate(w, b);
        }
        if (s.language) |l| {
            try w.writeAll(", ");
            try writeSafe(w, l);
        }
        if (s.title) |t| {
            try w.writeAll(", \"");
            try writeSafe(w, t);
            try w.writeByte('"');
        }
        try w.writeByte('\n');
    }
    if (p.chapters.len > 0) {
        try w.print("chapters:    {d}\n", .{p.chapters.len});
        for (p.chapters, 1..) |c, i| {
            try w.print("  {d:>3}  ", .{i});
            try writeClock(w, c.start);
            if (c.title) |t| {
                try w.writeAll("  ");
                try writeSafe(w, t);
            }
            try w.writeByte('\n');
        }
    }
    for (p.tags) |t| {
        try w.writeAll("tag:         ");
        try writeSafe(w, t.key);
        try w.writeByte('=');
        try writeSafe(w, t.value);
        try w.writeByte('\n');
    }
    if (all) {
        try w.print("metadata:    {d} entries\n", .{p.entries.len});
        try meta.writeText(w, p.entries, "  ");
    }
}

const sample =
    \\{"streams":[
    \\ {"index":0,"codec_name":"h264","profile":"High","codec_type":"video","width":1920,"height":1080,"pix_fmt":"yuv420p","r_frame_rate":"30000/1001","avg_frame_rate":"30000/1001","bit_rate":"4500000","tags":{"language":"und"}},
    \\ {"index":1,"codec_name":"aac","codec_type":"audio","sample_rate":"48000","channels":2,"channel_layout":"stereo","bit_rate":"128000","r_frame_rate":"0/0","avg_frame_rate":"0/0","tags":{"LANGUAGE":"eng","title":"Main\u001b[2J"}},
    \\ {"index":2,"codec_name":"subrip","codec_type":"subtitle"}],
    \\ "chapters":[{"id":1,"start_time":"0.000000","end_time":"60.5","tags":{"title":"Intro"}}],
    \\ "format":{"filename":"x.mkv","nb_streams":3,"format_name":"matroska,webm","format_long_name":"Matroska / WebM","duration":"3723.456","size":"123456789","bit_rate":"4700000","tags":{"title":"A film"},"future_field":1}}
;

test "parse: streams, chapters, tags, text-encoded numbers and frame rates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const p = try parse(arena.allocator(), sample);
    try t.expectEqualStrings("matroska,webm", p.format);
    try t.expectApproxEqAbs(@as(f64, 3723.456), p.duration.?, 1e-9);
    try t.expectEqual(@as(?u64, 123456789), p.size);
    try t.expectEqual(@as(usize, 3), p.streams.len);
    try t.expectEqual(Kind.video, p.streams[0].kind);
    try t.expectEqual(@as(?u32, 1920), p.streams[0].width);
    try t.expectApproxEqAbs(@as(f64, 29.97), p.streams[0].fps.?, 0.001);
    try t.expectEqual(@as(?u32, 48000), p.streams[1].sample_rate);
    try t.expect(p.streams[1].fps == null); // "0/0"
    try t.expectEqualStrings("eng", p.streams[1].language.?); // key matched ignoring case
    try t.expectEqual(@as(usize, 1), p.count(.audio));
    try t.expectEqual(@as(usize, 1), p.chapters.len);
    try t.expectEqualStrings("Intro", p.chapters[0].title.?);
    try t.expectEqualStrings("title", p.tags[0].key);
}

test "parse: not ffprobe output, missing format, bad numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    try t.expectError(error.InvalidProbe, parse(arena.allocator(), "not json"));
    try t.expectError(error.InvalidProbe, parse(arena.allocator(), "{}"));
    try t.expectError(error.InvalidProbe, parse(arena.allocator(), "[]"));
    const p = try parse(arena.allocator(), "{\"format\":{\"format_name\":\"x\",\"duration\":\"nan\",\"size\":\"-5\",\"bit_rate\":\"1e9\"}}");
    try t.expect(p.duration == null and p.size == null and p.bit_rate == null);
    try t.expectEqual(@as(usize, 0), p.streams.len);
}

test "text output: sanitised, readable, omits unknown values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const p = try parse(arena.allocator(), sample);
    var buf: [2048]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeText(&w, "a\x1bb.mkv", p);
    const out = w.buffered();
    try t.expect(std.mem.indexOf(u8, out, "a?b.mkv") != null);
    try t.expect(std.mem.indexOf(u8, out, "duration:    1:02:03.46") != null);
    try t.expect(std.mem.indexOf(u8, out, "video #0: h264 (High), 1920x1080, 29.97 fps, yuv420p, 4.5 Mb/s, und") != null);
    try t.expect(std.mem.indexOf(u8, out, "audio #1: aac, 48000 Hz, stereo, 128 kb/s, eng, \"Main?[2J\"") != null);
    try t.expect(std.mem.indexOf(u8, out, "subtitle #2: subrip\n") != null);
    try t.expect(std.mem.indexOf(u8, out, "    1  0:00:00.00  Intro") != null);
}

test "json output parses back as JSON and carries the fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const p = try parse(arena.allocator(), sample);
    var buf: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeJson(&w, "x\"y.mkv", p);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), w.buffered(), .{});
    try t.expectEqualStrings("x\"y.mkv", v.object.get("file").?.string);
    try t.expectEqual(@as(usize, 3), v.object.get("streams").?.array.items.len);
    try t.expectEqualStrings("video", v.object.get("streams").?.array.items[0].object.get("type").?.string);
}

test "argv takes the name only as the argument of -i, as a file: URL" {
    var buf: [16][]const u8 = undefined;
    const a = argv(&buf, "file:-evil");
    try std.testing.expectEqualStrings("-i", a[a.len - 2]);
    try std.testing.expectEqualStrings("file:-evil", a[a.len - 1]);
    try std.testing.expectEqualStrings("file", a[a.len - 3]);
}

test "our own JSON reads back as the same probe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const p = try parse(arena.allocator(), sample);
    var buf: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte('[');
    try writeJson(&w, "a.mkv", p);
    try w.writeByte(']');
    const files = try parseJson(arena.allocator(), w.buffered());
    try t.expectEqual(@as(usize, 1), files.len);
    try t.expectEqualStrings("a.mkv", files[0].path);
    const q = files[0].probe;
    try t.expectEqual(@as(usize, 3), q.streams.len);
    try t.expectEqual(Kind.audio, q.streams[1].kind);
    try t.expectApproxEqAbs(p.duration.?, q.duration.?, 0.001);
    try t.expectEqualStrings("Intro", q.chapters[0].title.?);
    try t.expectEqual(@as(usize, 1), q.tags.len);
    try t.expectError(error.InvalidProbe, parseJson(arena.allocator(), "{}"));
}

test "our own JSON keeps every field of every stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const al = arena.allocator();
    const p = try parse(al, sample);
    var first: [8192]u8 = undefined;
    var w = Io.Writer.fixed(&first);
    try w.writeByte('[');
    try writeJson(&w, "a.mkv", p);
    try w.writeByte(']');
    const q = (try parseJson(al, w.buffered()))[0].probe;
    try t.expectEqualStrings(p.format, q.format);
    try t.expectEqualStrings(p.format_long.?, q.format_long.?);
    try t.expectEqual(p.size, q.size);
    try t.expectEqual(p.bit_rate, q.bit_rate);
    try t.expectEqual(p.streams.len, q.streams.len);
    for (p.streams, q.streams) |a, b| {
        try t.expectEqual(a.index, b.index);
        try t.expectEqual(a.kind, b.kind);
        try t.expectEqual(a.width, b.width);
        try t.expectEqual(a.height, b.height);
        try t.expectEqual(a.sample_rate, b.sample_rate);
        try t.expectEqual(a.channels, b.channels);
        try t.expectEqual(a.bit_rate, b.bit_rate);
        try t.expect((a.fps == null) == (b.fps == null));
        if (a.fps) |f| try t.expectApproxEqAbs(f, b.fps.?, 0.001);
        inline for (.{ "codec", "profile", "pix_fmt", "channel_layout", "language", "title" }) |name| {
            const x: ?[]const u8 = @field(a, name);
            const y: ?[]const u8 = @field(b, name);
            try t.expect((x == null) == (y == null));
            if (x) |text| try t.expectEqualStrings(text, y.?);
        }
    }
    // Written again, the same text.
    var second: [8192]u8 = undefined;
    var w2 = Io.Writer.fixed(&second);
    try w2.writeByte('[');
    try writeJson(&w2, "a.mkv", q);
    try w2.writeByte(']');
    try t.expectEqualStrings(w.buffered(), w2.buffered());
}

test "cover art is not video; turned and stretched pictures have a shown size" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = std.testing;
    const p = try parse(arena.allocator(),
        \\{"format":{"format_name":"x"},"streams":[
        \\{"codec_type":"video","width":640,"height":360,"side_data_list":[{"rotation":-90}]},
        \\{"codec_type":"video","width":720,"height":576,"sample_aspect_ratio":"64:45"},
        \\{"codec_type":"video","width":300,"height":300,"disposition":{"attached_pic":1}}]}
    );
    try t.expectEqual(@as(u32, 360), p.streams[0].shownSize().?.width);
    try t.expectEqual(@as(u32, 1024), p.streams[1].shownSize().?.width);
    try t.expectEqual(@as(usize, 2), p.count(.video));
}
