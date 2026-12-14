// SPDX-License-Identifier: GPL-2.0-or-later
//! vgrep: list the video and audio files whose metadata matches criteria.
//! Frontend over `media/video/{probe,filter}.zig`; metadata comes from ffprobe.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const probe = root.media.video.probe;
const filter_mod = root.media.video.filter;
const frames = root.media.video.frames;

const help_text =
    \\Usage: vgrep [OPTION]... [FILE|DIRECTORY]...
    \\List the video and audio files whose metadata matches all the given
    \\criteria. Metadata is read with ffprobe (FFmpeg), which must be installed.
    \\With no operand, the current directory is searched. In a directory, only
    \\files with a common media extension are examined; a file named on the
    \\command line is always examined.
    \\
    \\Criteria:
    \\      --min-duration=T, --max-duration=T   seconds or [[H:]M:]S
    \\      --min-width=N  --max-width=N         first video stream, pixels
    \\      --min-height=N --max-height=N
    \\      --min-fps=N    --max-fps=N
    \\      --min-bitrate=N, --max-bitrate=N     overall, bits per second
    \\      --min-size=N,  --max-size=N          bytes; K, M, G suffixes allowed
    \\      --orientation=NAME                   landscape, portrait or square
    \\      --video-codec=TEXT, --audio-codec=TEXT   text in a stream's codec name,
    \\                                             ignoring case
    \\      --container=TEXT                     text in the container name
    \\      --title=TEXT                         text in the title tag
    \\      --language=CODE                      a stream in this language
    \\      --video, --no-video, --audio, --no-audio
    \\      --subtitles, --no-subtitles, --chapters, --no-chapters
    \\
    \\Any tag, custom ones included (container, stream and chapter tags):
    \\      --meta=KEY[=TEXT]    some tag named KEY (ignoring case; * stands for any
    \\                             characters; group:KEY names the group: format,
    \\                             stream0, stream1, chapter0, ...) and, with TEXT,
    \\                             a value that holds TEXT; --meta=KEY needs only
    \\                             the key and --meta==TEXT any key; repeat for more
    \\      --meta-text=TEXT     some value holds TEXT (vinfo --all lists the tags)
    \\
    \\Behaviour:
    \\  -r, --recursive         descend into directories (symbolic links are
    \\                            not followed)
    \\  -v, --invert            list files that do NOT match
    \\  -c, --count             print only the number of matching files
    \\  -0, --null              end each name with NUL instead of newline
    \\      --sort=KEY          sort by name, size, duration, width, height or
    \\                            bitrate (files without the value last)
    \\      --reverse           reverse the sort order
    \\  -J, --from-json         read the JSON that vinfo --json or vgrep --json
    \\                            wrote from standard input instead of searching
    \\  -j, --json[=lines]      write a JSON array of objects (as vinfo --json);
    \\                            with -c, {"count":N,"total":true}
    \\      --json-in           files from JSON records on stdin
    \\  -h, --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\Exit status: 0 a file matched; 1 none matched; 2 usage error or a file
    \\could not be read; 3 ffprobe is not installed; 4 output error.
    \\
    \\Examples:
    \\  vgrep -r --video --no-audio ~/Videos
    \\  vinfo --json *.mkv > all.json
    \\
    \\See vgrep(1) in the manual (man vgrep).
    \\
;

const media_extensions = [_][]const u8{
    "mp4", "m4v",  "mkv", "webm", "avi",  "mov", "mpg", "mpeg", "ts",  "m2ts", "flv", "wmv", "ogv", "3gp",
    "mp3", "flac", "ogg", "oga",  "opus", "wav", "m4a", "aac",  "wma", "aiff", "aif", "mka",
};

fn isMediaName(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const ext = name[dot + 1 ..];
    for (media_extensions) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

const SortKey = enum { name, size, duration, width, height, bitrate };

const Options = struct {
    filter: filter_mod.Filter = .{},
    /// `--meta` and `--meta-text`: each must be met by some tag.
    queries: [max_queries]root.media.meta.Query = undefined,
    n_queries: usize = 0,
    recursive: bool = false,
    invert: bool = false,
    count_only: bool = false,
    nul: bool = false,
    json: ?root.pipeline.Json = null,
    from_json: bool = false,
    sort: ?SortKey = null,
    reverse: bool = false,
};

/// Parse a byte count with an optional K, M or G (powers of 1024) suffix.
fn parseSize(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var digits = text;
    var mult: u64 = 1;
    switch (text[text.len - 1]) {
        'k', 'K' => mult = 1 << 10,
        'm', 'M' => mult = 1 << 20,
        'g', 'G' => mult = 1 << 30,
        else => {},
    }
    if (mult != 1) digits = text[0 .. text.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.mul(u64, n, mult) catch null;
}

const id_min_duration = 1100;
const id_max_duration = 1101;
const id_min_width = 1102;
const id_max_width = 1103;
const id_min_height = 1104;
const id_max_height = 1105;
const id_min_fps = 1106;
const id_max_fps = 1107;
const id_min_bitrate = 1108;
const id_max_bitrate = 1109;
const id_min_size = 1110;
const id_max_size = 1111;
const id_orientation = 1112;
const id_video_codec = 1113;
const id_audio_codec = 1114;
const id_container = 1115;
const id_title = 1116;
const id_language = 1117;
const id_video = 1118;
const id_no_video = 1119;
const id_audio = 1120;
const id_no_audio = 1121;
const id_subtitles = 1122;
const id_no_subtitles = 1123;
const id_chapters = 1124;
const id_no_chapters = 1125;
const id_sort = 1126;
const id_reverse = 1127;
const id_meta = 1128;
const id_meta_text = 1129;
const max_queries = 16;

pub fn main(ctx: cli.Context) u8 {
    var o: Options = .{};
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hrvc0jJ", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "invert", .id = 'v' },
        .{ .name = "count", .id = 'c' },
        .{ .name = "null", .id = '0' },
        .{ .name = "json", .arg = .optional, .id = 'j' },
        .{ .name = "from-json", .id = 'J' },
        .{ .name = "min-duration", .arg = .required, .id = id_min_duration },
        .{ .name = "max-duration", .arg = .required, .id = id_max_duration },
        .{ .name = "min-width", .arg = .required, .id = id_min_width },
        .{ .name = "max-width", .arg = .required, .id = id_max_width },
        .{ .name = "min-height", .arg = .required, .id = id_min_height },
        .{ .name = "max-height", .arg = .required, .id = id_max_height },
        .{ .name = "min-fps", .arg = .required, .id = id_min_fps },
        .{ .name = "max-fps", .arg = .required, .id = id_max_fps },
        .{ .name = "min-bitrate", .arg = .required, .id = id_min_bitrate },
        .{ .name = "max-bitrate", .arg = .required, .id = id_max_bitrate },
        .{ .name = "min-size", .arg = .required, .id = id_min_size },
        .{ .name = "max-size", .arg = .required, .id = id_max_size },
        .{ .name = "orientation", .arg = .required, .id = id_orientation },
        .{ .name = "video-codec", .arg = .required, .id = id_video_codec },
        .{ .name = "audio-codec", .arg = .required, .id = id_audio_codec },
        .{ .name = "container", .arg = .required, .id = id_container },
        .{ .name = "title", .arg = .required, .id = id_title },
        .{ .name = "language", .arg = .required, .id = id_language },
        .{ .name = "video", .id = id_video },
        .{ .name = "no-video", .id = id_no_video },
        .{ .name = "audio", .id = id_audio },
        .{ .name = "no-audio", .id = id_no_audio },
        .{ .name = "subtitles", .id = id_subtitles },
        .{ .name = "no-subtitles", .id = id_no_subtitles },
        .{ .name = "chapters", .id = id_chapters },
        .{ .name = "no-chapters", .id = id_no_chapters },
        .{ .name = "sort", .arg = .required, .id = id_sort },
        .{ .name = "reverse", .id = id_reverse },
        .{ .name = "meta", .arg = .required, .id = id_meta },
        .{ .name = "meta-text", .arg = .required, .id = id_meta_text },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |opt| switch (opt.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "vgrep (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'r' => o.recursive = true,
            'v' => o.invert = true,
            'c' => o.count_only = true,
            '0' => o.nul = true,
            'j' => o.json = root.pipeline.jsonValue(ctx, opt.arg) orelse return 2,
            'J' => o.from_json = true,
            id_min_duration, id_max_duration => {
                const t = frames.parseTime(opt.arg.?) orelse return badValue(ctx, opt.arg.?);
                if (opt.id == id_min_duration) o.filter.min_duration = t else o.filter.max_duration = t;
            },
            id_min_fps, id_max_fps => {
                const v = std.fmt.parseFloat(f64, opt.arg.?) catch return badValue(ctx, opt.arg.?);
                if (!std.math.isFinite(v) or v < 0) return badValue(ctx, opt.arg.?);
                if (opt.id == id_min_fps) o.filter.min_fps = v else o.filter.max_fps = v;
            },
            id_min_width, id_max_width, id_min_height, id_max_height => {
                const n = std.fmt.parseInt(u32, opt.arg.?, 10) catch return badValue(ctx, opt.arg.?);
                switch (opt.id) {
                    id_min_width => o.filter.min_width = n,
                    id_max_width => o.filter.max_width = n,
                    id_min_height => o.filter.min_height = n,
                    else => o.filter.max_height = n,
                }
            },
            id_min_bitrate, id_max_bitrate, id_min_size, id_max_size => {
                const n = parseSize(opt.arg.?) orelse return badValue(ctx, opt.arg.?);
                switch (opt.id) {
                    id_min_bitrate => o.filter.min_bitrate = n,
                    id_max_bitrate => o.filter.max_bitrate = n,
                    id_min_size => o.filter.min_size = n,
                    else => o.filter.max_size = n,
                }
            },
            id_orientation => o.filter.orientation = filter_mod.Orientation.parse(opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid orientation: '{s}' (use landscape, portrait or square)", .{opt.arg.?});
                return 2;
            },
            id_meta, id_meta_text => {
                const q: root.media.meta.Query = if (opt.id == id_meta)
                    root.media.meta.parseQuery(opt.arg.?) orelse {
                        getopt.usageError(ctx, "--meta needs KEY, KEY=TEXT or =TEXT", .{});
                        return 2;
                    }
                else if (opt.arg.?.len == 0) {
                    getopt.usageError(ctx, "--meta-text needs some text", .{});
                    return 2;
                } else .{ .value = opt.arg.? };
                if (o.n_queries == max_queries) {
                    getopt.usageError(ctx, "at most {d} --meta terms", .{max_queries});
                    return 2;
                }
                o.queries[o.n_queries] = q;
                o.n_queries += 1;
            },
            id_video_codec => o.filter.video_codec = opt.arg.?,
            id_audio_codec => o.filter.audio_codec = opt.arg.?,
            id_container => o.filter.container = opt.arg.?,
            id_title => o.filter.title = opt.arg.?,
            id_language => o.filter.language = opt.arg.?,
            id_video => o.filter.has_video = true,
            id_no_video => o.filter.has_video = false,
            id_audio => o.filter.has_audio = true,
            id_no_audio => o.filter.has_audio = false,
            id_subtitles => o.filter.has_subtitles = true,
            id_no_subtitles => o.filter.has_subtitles = false,
            id_chapters => o.filter.has_chapters = true,
            id_no_chapters => o.filter.has_chapters = false,
            id_sort => o.sort = std.meta.stringToEnum(SortKey, opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid sort key: '{s}' (use name, size, duration, width, height or bitrate)", .{opt.arg.?});
                return 2;
            },
            id_reverse => o.reverse = true,
            else => unreachable,
        },
    };
    if (o.reverse and o.sort == null) {
        getopt.usageError(ctx, "--reverse needs --sort", .{});
        return 2;
    }
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const operands = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .nothing = 1 })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (o.n_queries > 0 and o.from_json) {
        getopt.usageError(ctx, "--meta and --meta-text read the files, so they cannot be combined with --from-json", .{});
        return 2;
    }
    if (o.from_json and operands.len != 0) {
        getopt.usageError(ctx, "--from-json reads standard input and takes no file operands", .{});
        return 2;
    }

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    var run: Run = .{ .ctx = ctx, .o = o, .w = &out.interface, .arena = std.heap.ArenaAllocator.init(ctx.gpa) };
    defer run.arena.deinit();

    if (!o.count_only) root.pipeline.begin(run.w, o.json) catch return 4;
    if (o.from_json) {
        run.fromJson();
    } else if (operands.len == 0) {
        run.searchOperand(".");
    } else for (operands) |path| run.searchOperand(path);
    if (run.missing_backend) return 3;
    if (!run.failed_output) run.printSorted();
    if (run.failed_output) return 4;

    if (o.count_only) {
        (if (o.json != null) run.w.print("{{\"count\":{d},\"total\":true}}\n", .{run.matches}) else run.w.print("{d}\n", .{run.matches})) catch return 4;
    } else root.pipeline.end(run.w, o.json) catch return 4;
    run.w.flush() catch return 4;
    if (run.errors) return 2;
    return if (run.matches > 0) 0 else 1;
}

fn badValue(ctx: cli.Context, arg: []const u8) u8 {
    getopt.usageError(ctx, "invalid value: '{s}'", .{arg});
    return 2;
}

const Held = struct { path: []const u8, probe: probe.Probe };

const Run = struct {
    ctx: cli.Context,
    o: Options,
    w: *Io.Writer,
    /// Everything kept for sorting lives here; so do the per-file probes of
    /// an unsorted search until the file has been shown.
    arena: std.heap.ArenaAllocator,
    held: std.ArrayList(Held) = .empty,
    matches: u64 = 0,
    errors: bool = false,
    failed_output: bool = false,
    missing_backend: bool = false,

    fn searchOperand(r: *Run, path: []const u8) void {
        const cwd = Io.Dir.cwd();
        const st = cwd.statFile(r.ctx.io, path, .{}) catch |e| {
            r.fail(path, e);
            return;
        };
        if (st.kind != .directory) {
            r.checkFile(path);
            return;
        }
        var dir = cwd.openDir(r.ctx.io, path, .{ .iterate = true }) catch |e| {
            r.fail(path, e);
            return;
        };
        defer dir.close(r.ctx.io);
        var walker = dir.walkSelectively(r.ctx.gpa) catch {
            safe_text.warn(r.ctx, "out of memory", .{});
            r.errors = true;
            return;
        };
        defer walker.deinit();
        const prefix = std.mem.trimEnd(u8, path, "/");
        while (!r.failed_output and !r.missing_backend) {
            const entry = (walker.next(r.ctx.io) catch |e| {
                r.fail(path, e);
                continue;
            }) orelse break;
            switch (entry.kind) {
                .directory => if (r.o.recursive) walker.enter(r.ctx.io, entry) catch |e| r.fail(entry.path, e),
                .file => {
                    if (!isMediaName(entry.basename)) continue;
                    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const shown = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ prefix, entry.path }) catch {
                        safe_text.warn(r.ctx, "{s}/{s}: path too long", .{ prefix, entry.path });
                        r.errors = true;
                        continue;
                    };
                    r.checkFile(shown);
                },
                else => {},
            }
        }
    }

    fn fail(r: *Run, path: []const u8, e: anyerror) void {
        switch (e) {
            error.FileNotFound => safe_text.warn(r.ctx, "{s}: no such file or directory", .{path}),
            error.AccessDenied, error.PermissionDenied => safe_text.warn(r.ctx, "{s}: permission denied", .{path}),
            else => safe_text.warn(r.ctx, "{s}: {s}", .{ path, @errorName(e) }),
        }
        r.errors = true;
    }

    fn checkFile(r: *Run, path: []const u8) void {
        const a = r.arena.allocator();
        const result = probe.run(a, r.ctx.io, path) catch |e| {
            switch (e) {
                error.NotInstalled => {
                    safe_text.warn(r.ctx, "ffprobe not found: install FFmpeg to search video and audio files", .{});
                    r.missing_backend = true;
                    return;
                },
                // A file that is not media is simply not listed, as with igrep.
                error.Failed, error.InvalidProbe => {},
                error.Timeout => {
                    safe_text.warn(r.ctx, "{s}: ffprobe took too long", .{path});
                    r.errors = true;
                },
                error.TooMuchOutput => {
                    safe_text.warn(r.ctx, "{s}: ffprobe wrote too much output", .{path});
                    r.errors = true;
                },
                error.OutOfMemory => {
                    safe_text.warn(r.ctx, "out of memory", .{});
                    r.errors = true;
                },
            }
            return;
        };
        r.consider(path, result);
    }

    fn consider(r: *Run, path: []const u8, p: probe.Probe) void {
        const ok = r.o.filter.matches(p) and root.media.meta.matchesAll(p.entries, r.o.queries[0..r.o.n_queries]);
        if (ok == r.o.invert) return;
        r.matches += 1;
        if (r.o.count_only) return;
        if (r.o.sort != null) {
            const a = r.arena.allocator();
            r.held.append(a, .{ .path = a.dupe(u8, path) catch return, .probe = p }) catch return;
            return;
        }
        writeMatch(r.w, r.o, r.matches == 1, path, p) catch {
            r.failed_output = true;
        };
    }

    fn fromJson(r: *Run) void {
        var rbuf: [4096]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(r.ctx.io, &rbuf);
        const bytes = stdin.interface.allocRemaining(r.ctx.gpa, .limited(256 * 1024 * 1024)) catch {
            safe_text.warn(r.ctx, "standard input: cannot be read (or is larger than 256 MiB)", .{});
            r.errors = true;
            return;
        };
        defer r.ctx.gpa.free(bytes);
        const files = probe.parseJson(r.arena.allocator(), root.pipeline.asArray(r.arena.allocator(), bytes)) catch {
            safe_text.warn(r.ctx, "standard input: not a JSON array of media objects as written by vinfo or vgrep --json", .{});
            r.errors = true;
            return;
        };
        for (files) |f| {
            if (r.failed_output) return;
            r.consider(f.path, f.probe);
        }
    }

    fn printSorted(r: *Run) void {
        const key = r.o.sort orelse return;
        const ctx: SortCtx = .{ .key = key, .reverse = r.o.reverse };
        std.mem.sort(Held, r.held.items, ctx, SortCtx.less);
        for (r.held.items, 0..) |h, n| {
            writeMatch(r.w, r.o, n == 0, h.path, h.probe) catch {
                r.failed_output = true;
                return;
            };
        }
    }
};

const SortCtx = struct {
    key: SortKey,
    reverse: bool,

    fn number(c: SortCtx, h: Held) ?f64 {
        const p = h.probe;
        return switch (c.key) {
            .name => null,
            .size => if (p.size) |s| @floatFromInt(s) else null,
            .duration => p.duration,
            .bitrate => if (p.bit_rate) |b| @floatFromInt(b) else null,
            .width => if (filter_mod.firstVideo(p)) |v| (if (v.width) |x| @as(f64, @floatFromInt(x)) else null) else null,
            .height => if (filter_mod.firstVideo(p)) |v| (if (v.height) |x| @as(f64, @floatFromInt(x)) else null) else null,
        };
    }

    fn less(c: SortCtx, a: Held, b: Held) bool {
        if (c.key == .name) {
            const o = std.mem.order(u8, a.path, b.path);
            return if (c.reverse) o == .gt else o == .lt;
        }
        const x = c.number(a);
        const y = c.number(b);
        // Files without the value come last whichever way the order runs.
        if ((x == null) != (y == null)) return x != null;
        if (x != null and x.? != y.?) return if (c.reverse) x.? > y.? else x.? < y.?;
        return std.mem.order(u8, a.path, b.path) == .lt;
    }
};

fn writeMatch(w: *Io.Writer, o: Options, first: bool, path: []const u8, p: probe.Probe) Io.Writer.Error!void {
    if (o.json != null) {
        try root.pipeline.separate(w, o.json, first);
        try probe.writeJson(w, path, p);
        return root.pipeline.finish(w, o.json);
    }
    if (o.nul) {
        try w.writeAll(path);
        try w.writeByte(0);
        return;
    }
    try probe.writeSafe(w, path);
    try w.writeByte('\n');
}

test "media extensions are matched ignoring case, and only at the end" {
    const t = std.testing;
    try t.expect(isMediaName("a.MKV"));
    try t.expect(isMediaName("x.tar.mp3"));
    try t.expect(!isMediaName("mp4"));
    try t.expect(!isMediaName("a.txt"));
    try t.expect(!isMediaName("a.mp4.txt"));
}

test "sizes take K, M and G suffixes" {
    const t = std.testing;
    try t.expectEqual(@as(?u64, 5), parseSize("5"));
    try t.expectEqual(@as(?u64, 2048), parseSize("2K"));
    try t.expectEqual(@as(?u64, 3 << 20), parseSize("3m"));
    try t.expect(parseSize("") == null);
    try t.expect(parseSize("K") == null);
    try t.expect(parseSize("99999999999G") == null);
}

test "sorting puts files without the value last, in either direction" {
    const t = std.testing;
    const mk = struct {
        fn f(path: []const u8, dur: ?f64) Held {
            return .{ .path = path, .probe = .{ .format = "x", .duration = dur } };
        }
    }.f;
    var items = [_]Held{ mk("b", 5), mk("a", null), mk("c", 1) };
    std.mem.sort(Held, &items, SortCtx{ .key = .duration, .reverse = false }, SortCtx.less);
    try t.expectEqualStrings("c", items[0].path);
    try t.expectEqualStrings("a", items[2].path);
    std.mem.sort(Held, &items, SortCtx{ .key = .duration, .reverse = true }, SortCtx.less);
    try t.expectEqualStrings("b", items[0].path);
    try t.expectEqualStrings("a", items[2].path);
}
