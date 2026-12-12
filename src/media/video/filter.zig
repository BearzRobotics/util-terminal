// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Criteria for choosing video and audio files by what ffprobe reports
//! (`probe.zig`). All given criteria must hold; one that needs a value the
//! file does not state is not met.

const std = @import("std");
const probe = @import("probe.zig");

pub const Orientation = enum {
    landscape,
    portrait,
    square,

    pub fn parse(s: []const u8) ?Orientation {
        return std.meta.stringToEnum(Orientation, s);
    }
};

pub const Filter = struct {
    /// Seconds.
    min_duration: ?f64 = null,
    max_duration: ?f64 = null,
    min_width: ?u32 = null,
    max_width: ?u32 = null,
    min_height: ?u32 = null,
    max_height: ?u32 = null,
    min_fps: ?f64 = null,
    max_fps: ?f64 = null,
    /// Overall bit rate, bits per second.
    min_bitrate: ?u64 = null,
    max_bitrate: ?u64 = null,
    min_size: ?u64 = null,
    max_size: ?u64 = null,
    orientation: ?Orientation = null,
    /// Case-insensitive text in the name of the video / audio codec of any
    /// such stream.
    video_codec: ?[]const u8 = null,
    audio_codec: ?[]const u8 = null,
    /// Case-insensitive text in the container name.
    container: ?[]const u8 = null,
    /// Case-insensitive text in the title tag.
    title: ?[]const u8 = null,
    /// A stream whose language is exactly this (ignoring case).
    language: ?[]const u8 = null,
    has_video: ?bool = null,
    has_audio: ?bool = null,
    has_subtitles: ?bool = null,
    has_chapters: ?bool = null,

    pub fn matches(f: Filter, p: probe.Probe) bool {
        if (f.min_duration) |v| if ((p.duration orelse return false) < v) return false;
        if (f.max_duration) |v| if ((p.duration orelse return false) > v) return false;
        if (f.min_bitrate) |v| if ((p.bit_rate orelse return false) < v) return false;
        if (f.max_bitrate) |v| if ((p.bit_rate orelse return false) > v) return false;
        if (f.min_size) |v| if ((p.size orelse return false) < v) return false;
        if (f.max_size) |v| if ((p.size orelse return false) > v) return false;
        if (f.container) |t| if (std.ascii.findIgnoreCase(p.format, t) == null) return false;
        if (f.has_video) |want| if ((p.count(.video) > 0) != want) return false;
        if (f.has_audio) |want| if ((p.count(.audio) > 0) != want) return false;
        if (f.has_subtitles) |want| if ((p.count(.subtitle) > 0) != want) return false;
        if (f.has_chapters) |want| if ((p.chapters.len > 0) != want) return false;
        if (f.video_codec) |t| if (!anyCodec(p, .video, t)) return false;
        if (f.audio_codec) |t| if (!anyCodec(p, .audio, t)) return false;
        if (f.title) |t| {
            var found = false;
            for (p.tags) |tag| {
                if (std.ascii.eqlIgnoreCase(tag.key, "title") and std.ascii.findIgnoreCase(tag.value, t) != null) found = true;
            }
            if (!found) return false;
        }
        if (f.language) |l| {
            var found = false;
            for (p.streams) |s| {
                if (s.language) |sl| {
                    if (std.ascii.eqlIgnoreCase(sl, l)) found = true;
                }
            }
            if (!found) return false;
        }
        if (f.needsVideoStream()) {
            const v = firstVideo(p) orelse return false;
            if (f.min_width) |x| if ((v.width orelse return false) < x) return false;
            if (f.max_width) |x| if ((v.width orelse return false) > x) return false;
            if (f.min_height) |x| if ((v.height orelse return false) < x) return false;
            if (f.max_height) |x| if ((v.height orelse return false) > x) return false;
            if (f.min_fps) |x| if ((v.fps orelse return false) < x) return false;
            if (f.max_fps) |x| if ((v.fps orelse return false) > x) return false;
            if (f.orientation) |o| {
                const shown = v.shownSize() orelse return false;
                const w = shown.width;
                const h = shown.height;
                const have: Orientation = if (w > h) .landscape else if (w < h) .portrait else .square;
                if (have != o) return false;
            }
        }
        return true;
    }

    fn needsVideoStream(f: Filter) bool {
        return f.min_width != null or f.max_width != null or f.min_height != null or f.max_height != null or
            f.min_fps != null or f.max_fps != null or f.orientation != null;
    }
};

/// The first video stream that is a real picture, not cover art or a thumbnail
/// stream: those have no frame rate, and a file with only such streams has
/// the picture's size but no moving video.
/// How long the picture lasts: the first video stream's own length where it
/// has one, else the container's (which is the longest stream: a long sound
/// under a short picture would put every position past the last frame).
pub fn videoDuration(p: probe.Probe) ?f64 {
    if (firstVideo(p)) |v| if (v.duration) |d| if (d > 0) return d;
    return p.duration;
}

pub fn firstVideo(p: probe.Probe) ?probe.Stream {
    for (p.streams) |s| {
        if (s.kind == .video) return s;
    }
    return null;
}

fn anyCodec(p: probe.Probe, kind: probe.Kind, text: []const u8) bool {
    for (p.streams) |s| {
        if (s.kind != kind) continue;
        if (s.codec) |c| {
            if (std.ascii.findIgnoreCase(c, text) != null) return true;
        }
    }
    return false;
}

const testing = std.testing;

fn sampleProbe() probe.Probe {
    const streams = [_]probe.Stream{
        .{ .index = 0, .kind = .video, .codec = "h264", .width = 1920, .height = 1080, .fps = 29.97 },
        .{ .index = 1, .kind = .audio, .codec = "aac", .language = "eng" },
    };
    const tags = [_]probe.Tag{.{ .key = "TITLE", .value = "Big Film" }};
    return .{ .format = "matroska,webm", .duration = 100, .size = 5000, .bit_rate = 400, .streams = &streams, .tags = &tags };
}

test "criteria on duration, size, streams and tags" {
    const p = sampleProbe();
    try testing.expect((Filter{}).matches(p));
    try testing.expect((Filter{ .min_duration = 100, .max_duration = 100 }).matches(p));
    try testing.expect(!(Filter{ .min_duration = 101 }).matches(p));
    try testing.expect((Filter{ .video_codec = "H264", .audio_codec = "aac" }).matches(p));
    try testing.expect(!(Filter{ .audio_codec = "opus" }).matches(p));
    try testing.expect((Filter{ .has_subtitles = false, .has_chapters = false }).matches(p));
    try testing.expect(!(Filter{ .has_subtitles = true }).matches(p));
    try testing.expect((Filter{ .title = "big" }).matches(p));
    try testing.expect((Filter{ .language = "ENG" }).matches(p));
    try testing.expect(!(Filter{ .language = "fra" }).matches(p));
    try testing.expect((Filter{ .container = "matroska" }).matches(p));
    try testing.expect((Filter{ .min_size = 5000, .max_bitrate = 400 }).matches(p));
}

test "criteria on the picture; audio-only files do not meet them" {
    const p = sampleProbe();
    try testing.expect((Filter{ .min_width = 1920, .min_height = 1080, .orientation = .landscape }).matches(p));
    try testing.expect(!(Filter{ .orientation = .portrait }).matches(p));
    try testing.expect((Filter{ .min_fps = 29, .max_fps = 30 }).matches(p));
    try testing.expect(!(Filter{ .min_fps = 30 }).matches(p));
    const audio = probe.Probe{ .format = "flac", .streams = &.{.{ .index = 0, .kind = .audio, .codec = "flac" }} };
    try testing.expect(!(Filter{ .min_width = 1 }).matches(audio));
    try testing.expect((Filter{ .has_video = false, .has_audio = true }).matches(audio));
    try testing.expect(!(Filter{ .min_duration = 1 }).matches(audio)); // duration unknown
}
