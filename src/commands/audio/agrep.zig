// SPDX-License-Identifier: GPL-2.0-or-later
//! agrep: list the audio files whose metadata matches criteria. Frontend over
//! `media/audio/{info,filter}.zig`; metadata is read in pure Zig.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const info_mod = root.media.audio.info;
const filter_mod = root.media.audio.filter;
const frames = root.media.video.frames;

const help_text =
    \\Usage: agrep [OPTION]... [FILE|DIRECTORY]...
    \\List the audio files whose metadata matches all the given criteria. WAV,
    \\FLAC, MP3 and Ogg (Vorbis, Opus) are read directly; nothing is decoded.
    \\With no operand, the current directory is searched. In a directory only
    \\files named .wav .flac .mp3 .ogg .oga .opus are examined; a file named on
    \\the command line is always examined.
    \\
    \\Criteria (text matches ignore case and match anywhere in the value):
    \\  -f, --format=LIST       wav, flac, mp3, ogg (comma separated)
    \\      --codec=TEXT        codec name, e.g. opus, vorbis, pcm
    \\      --title=TEXT  --artist=TEXT  --album=TEXT  --genre=TEXT
    \\      --min-year=N, --max-year=N   year in the date tag
    \\      --min-duration=T, --max-duration=T   seconds or [[H:]M:]S
    \\      --min-rate=N, --max-rate=N           sample rate in Hz
    \\      --channels=N
    \\      --min-bits=N                         bits per sample
    \\      --min-bitrate=N, --max-bitrate=N     bits per second
    \\      --min-size=N, --max-size=N           bytes; K, M, G suffixes allowed
    \\      --lossless, --lossy
    \\      --cover, --no-cover                  embedded picture
    \\      --tagged, --untagged                 has any tag
    \\
    \\Any tag, custom ones included (ID3 frames, Vorbis comments, WAV items):
    \\      --meta=KEY[=TEXT]    some entry named KEY (ignoring case; * stands for
    \\                             any characters; group:KEY names the group: id3,
    \\                             id3v1, vorbis, wav) and, with TEXT, a value that
    \\                             holds TEXT; --meta=KEY needs only the key and
    \\                             --meta==TEXT any key; repeat for more
    \\      --meta-text=TEXT     some value holds TEXT (ainfo --all lists the tags)
    \\
    \\Behaviour:
    \\  -r, --recursive         descend into directories (links not followed)
    \\  -v, --invert            list files that do NOT match
    \\  -c, --count             print only the number of matching files
    \\  -0, --null              end each name with NUL instead of newline
    \\      --sort=KEY          name, size, duration, bitrate, rate, title,
    \\                            artist, album or date (missing values last)
    \\      --reverse           reverse the sort order
    \\  -J, --from-json         read the JSON that ainfo --json or agrep --json
    \\                            wrote from standard input
    \\  -j, --json[=lines]      write a JSON array (as ainfo --json); with -c,
    \\                            {"count":N,"total":true}
    \\      --json-in           files from JSON records on stdin
    \\  -h, --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\Exit status: 0 a file matched; 1 none matched; 2 usage error or a file
    \\could not be read; 4 output error.
    \\
    \\Examples:
    \\  agrep -r --artist='the band' --lossless --min-year=2010 ~/Music
    \\  agrep -r --min-duration=10:00 --sort=duration --reverse ~/Music
    \\  agrep -r --untagged ~/Music
    \\
    \\See agrep(1) in the manual (man agrep).
    \\
;

const extensions = [_][]const u8{ "wav", "flac", "mp3", "ogg", "oga", "opus" };

fn isAudioName(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    for (extensions) |e| {
        if (std.ascii.eqlIgnoreCase(name[dot + 1 ..], e)) return true;
    }
    return false;
}

const SortKey = enum { name, size, duration, bitrate, rate, title, artist, album, date };

const Options = struct {
    filter: filter_mod.Filter = .{},
    recursive: bool = false,
    invert: bool = false,
    count_only: bool = false,
    nul: bool = false,
    json: ?root.pipeline.Json = null,
    from_json: bool = false,
    sort: ?SortKey = null,
    reverse: bool = false,
    /// `--meta` and `--meta-text`: each must be met by some tag.
    queries: [max_queries]root.media.meta.Query = undefined,
    n_queries: usize = 0,
};

const max_queries = 16;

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

const Opt = enum(u32) {
    codec = 1100,
    title,
    artist,
    album,
    genre,
    min_year,
    max_year,
    min_duration,
    max_duration,
    min_rate,
    max_rate,
    channels,
    min_bits,
    min_bitrate,
    max_bitrate,
    min_size,
    max_size,
    lossless,
    lossy,
    cover,
    no_cover,
    tagged,
    untagged,
    sort,
    reverse,
    meta,
    meta_text,
};

fn id(o: Opt) u32 {
    return @backingInt(o);
}

pub fn main(ctx: cli.Context) u8 {
    var o: Options = .{};
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hrvc0jJf:", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "invert", .id = 'v' },
        .{ .name = "count", .id = 'c' },
        .{ .name = "null", .id = '0' },
        .{ .name = "json", .arg = .optional, .id = 'j' },
        .{ .name = "from-json", .id = 'J' },
        .{ .name = "format", .arg = .required, .id = 'f' },
        .{ .name = "codec", .arg = .required, .id = id(.codec) },
        .{ .name = "title", .arg = .required, .id = id(.title) },
        .{ .name = "artist", .arg = .required, .id = id(.artist) },
        .{ .name = "album", .arg = .required, .id = id(.album) },
        .{ .name = "genre", .arg = .required, .id = id(.genre) },
        .{ .name = "min-year", .arg = .required, .id = id(.min_year) },
        .{ .name = "max-year", .arg = .required, .id = id(.max_year) },
        .{ .name = "min-duration", .arg = .required, .id = id(.min_duration) },
        .{ .name = "max-duration", .arg = .required, .id = id(.max_duration) },
        .{ .name = "min-rate", .arg = .required, .id = id(.min_rate) },
        .{ .name = "max-rate", .arg = .required, .id = id(.max_rate) },
        .{ .name = "channels", .arg = .required, .id = id(.channels) },
        .{ .name = "min-bits", .arg = .required, .id = id(.min_bits) },
        .{ .name = "min-bitrate", .arg = .required, .id = id(.min_bitrate) },
        .{ .name = "max-bitrate", .arg = .required, .id = id(.max_bitrate) },
        .{ .name = "min-size", .arg = .required, .id = id(.min_size) },
        .{ .name = "max-size", .arg = .required, .id = id(.max_size) },
        .{ .name = "lossless", .id = id(.lossless) },
        .{ .name = "lossy", .id = id(.lossy) },
        .{ .name = "cover", .id = id(.cover) },
        .{ .name = "no-cover", .id = id(.no_cover) },
        .{ .name = "tagged", .id = id(.tagged) },
        .{ .name = "untagged", .id = id(.untagged) },
        .{ .name = "sort", .arg = .required, .id = id(.sort) },
        .{ .name = "reverse", .id = id(.reverse) },
        .{ .name = "meta", .arg = .required, .id = id(.meta) },
        .{ .name = "meta-text", .arg = .required, .id = id(.meta_text) },
    });
    defer p.deinit();
    const f = &o.filter;
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |opt| {
            const arg = opt.arg orelse "";
            switch (opt.id) {
                root.pipeline.json_in_id => json_in = true,
                getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
                getopt.version_id => return if (cli.writeStdout(ctx.io, "agrep (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
                'r' => o.recursive = true,
                'v' => o.invert = true,
                'c' => o.count_only = true,
                '0' => o.nul = true,
                'j' => o.json = root.pipeline.jsonValue(ctx, opt.arg) orelse return 2,
                'J' => o.from_json = true,
                'f' => f.formats = filter_mod.parseFormats(arg) orelse return badValue(ctx, arg),
                else => {},
            }
            if (opt.id < 1100) continue;
            const which: Opt = @fromBackingInt(@intCast(opt.id));
            switch (which) {
                .codec => f.codec = arg,
                .title => f.title = arg,
                .artist => f.artist = arg,
                .album => f.album = arg,
                .genre => f.genre = arg,
                .min_year, .max_year, .min_rate, .max_rate, .channels, .min_bits => {
                    const n = std.fmt.parseInt(u32, arg, 10) catch return badValue(ctx, arg);
                    switch (which) {
                        .min_year => f.min_year = n,
                        .max_year => f.max_year = n,
                        .min_rate => f.min_sample_rate = n,
                        .max_rate => f.max_sample_rate = n,
                        .channels => f.channels = n,
                        else => f.min_bits = n,
                    }
                },
                .min_duration, .max_duration => {
                    const t = frames.parseTime(arg) orelse return badValue(ctx, arg);
                    if (which == .min_duration) f.min_duration = t else f.max_duration = t;
                },
                .min_bitrate, .max_bitrate, .min_size, .max_size => {
                    const n = parseSize(arg) orelse return badValue(ctx, arg);
                    switch (which) {
                        .min_bitrate => f.min_bitrate = n,
                        .max_bitrate => f.max_bitrate = n,
                        .min_size => f.min_size = n,
                        else => f.max_size = n,
                    }
                },
                .lossless => f.lossless = true,
                .lossy => f.lossless = false,
                .cover => f.cover = true,
                .no_cover => f.cover = false,
                .tagged => f.has_tags = true,
                .untagged => f.has_tags = false,
                .sort => o.sort = std.meta.stringToEnum(SortKey, arg) orelse {
                    getopt.usageError(ctx, "invalid sort key: '{s}' (use name, size, duration, bitrate, rate, title, artist, album or date)", .{arg});
                    return 2;
                },
                .reverse => o.reverse = true,
                .meta, .meta_text => {
                    const q: root.media.meta.Query = if (which == .meta)
                        root.media.meta.parseQuery(arg) orelse {
                            getopt.usageError(ctx, "--meta needs KEY, KEY=TEXT or =TEXT", .{});
                            return 2;
                        }
                    else if (arg.len == 0) {
                        getopt.usageError(ctx, "--meta-text needs some text", .{});
                        return 2;
                    } else .{ .value = arg };
                    if (o.n_queries == max_queries) {
                        getopt.usageError(ctx, "at most {d} --meta terms", .{max_queries});
                        return 2;
                    }
                    o.queries[o.n_queries] = q;
                    o.n_queries += 1;
                },
            }
        },
    };
    if (o.n_queries > 0 and o.from_json) {
        getopt.usageError(ctx, "--meta and --meta-text read the files, so they cannot be combined with --from-json", .{});
        return 2;
    }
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

const Run = struct {
    ctx: cli.Context,
    o: Options,
    w: *Io.Writer,
    arena: std.heap.ArenaAllocator,
    held: std.ArrayList(info_mod.File) = .empty,
    matches: u64 = 0,
    errors: bool = false,
    failed_output: bool = false,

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
        while (!r.failed_output) {
            const entry = (walker.next(r.ctx.io) catch |e| {
                r.fail(path, e);
                continue;
            }) orelse break;
            switch (entry.kind) {
                .directory => if (r.o.recursive) walker.enter(r.ctx.io, entry) catch |e| r.fail(entry.path, e),
                .file => {
                    if (!isAudioName(entry.basename)) continue;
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
        const file = Io.Dir.cwd().openFile(r.ctx.io, path, .{}) catch |e| {
            r.fail(path, e);
            return;
        };
        defer file.close(r.ctx.io);
        const size = (file.stat(r.ctx.io) catch |e| {
            r.fail(path, e);
            return;
        }).size;
        // Per-file data lives in a scratch arena unless the result is kept.
        var scratch = std.heap.ArenaAllocator.init(r.ctx.gpa);
        defer scratch.deinit();
        // Kept in the run's arena only when a match is listed for sorting.
        const target = scratch.allocator();
        const bytes = info_mod.readBytes(target, r.ctx.io, file) catch |e| {
            switch (e) {
                error.OutOfMemory => safe_text.warn(r.ctx, "out of memory", .{}),
                error.ReadFailed => safe_text.warn(r.ctx, "{s}: cannot read", .{path}),
            }
            r.errors = true;
            return;
        };
        const info = (info_mod.readParts(target, bytes) catch {
            safe_text.warn(r.ctx, "out of memory", .{});
            r.errors = true;
            return;
        }) orelse return; // not audio: never listed
        if (r.o.n_queries > 0) {
            const entries = root.media.audio.meta.collect(scratch.allocator(), bytes.head, bytes.tail, info) catch {
                safe_text.warn(r.ctx, "out of memory", .{});
                r.errors = true;
                return;
            };
            const ok = r.o.filter.matches(info, size) and root.media.meta.matchesAll(entries, r.o.queries[0..r.o.n_queries]);
            if (ok == r.o.invert) return;
            r.matches += 1;
            r.listMatch(path, size, info);
            return;
        }
        r.consider(path, size, info);
    }

    fn consider(r: *Run, path: []const u8, size: u64, info: info_mod.Info) void {
        if (r.o.filter.matches(info, size) == r.o.invert) return;
        r.matches += 1;
        r.listMatch(path, size, info);
    }

    fn listMatch(r: *Run, path: []const u8, size: u64, info: info_mod.Info) void {
        if (r.o.count_only) return;
        if (r.o.sort != null) {
            const a = r.arena.allocator();
            const kept = info.keep(a) catch return;
            r.held.append(a, .{ .path = a.dupe(u8, path) catch return, .size = size, .info = kept }) catch return;
            return;
        }
        writeMatch(r.w, r.o, r.matches == 1, path, size, info) catch {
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
        const files = info_mod.parseJson(r.arena.allocator(), root.pipeline.asArray(r.arena.allocator(), bytes)) catch {
            safe_text.warn(r.ctx, "standard input: not a JSON array of audio objects as written by ainfo or agrep --json", .{});
            r.errors = true;
            return;
        };
        for (files) |f| {
            if (r.failed_output) return;
            r.consider(f.path, f.size, f.info);
        }
    }

    fn printSorted(r: *Run) void {
        const key = r.o.sort orelse return;
        std.mem.sort(info_mod.File, r.held.items, SortCtx{ .key = key, .reverse = r.o.reverse }, SortCtx.less);
        for (r.held.items, 0..) |h, n| {
            writeMatch(r.w, r.o, n == 0, h.path, h.size, h.info) catch {
                r.failed_output = true;
                return;
            };
        }
    }
};

const SortCtx = struct {
    key: SortKey,
    reverse: bool,

    fn number(c: SortCtx, h: info_mod.File) ?f64 {
        return switch (c.key) {
            .size => @floatFromInt(h.size),
            .duration => h.info.duration,
            .bitrate => if (h.info.bit_rate) |b| @floatFromInt(b) else null,
            .rate => if (h.info.sample_rate) |b| @floatFromInt(b) else null,
            else => null,
        };
    }

    fn text(c: SortCtx, h: info_mod.File) ?[]const u8 {
        return switch (c.key) {
            .name => h.path,
            .title => h.info.tags.title,
            .artist => h.info.tags.artist,
            .album => h.info.tags.album,
            .date => h.info.tags.date,
            else => null,
        };
    }

    fn less(c: SortCtx, a: info_mod.File, b: info_mod.File) bool {
        switch (c.key) {
            .name, .title, .artist, .album, .date => {
                const x = c.text(a);
                const y = c.text(b);
                if ((x == null) != (y == null)) return x != null;
                if (x != null) {
                    const ord = std.ascii.orderIgnoreCase(x.?, y.?);
                    if (ord != .eq) return if (c.reverse) ord == .gt else ord == .lt;
                }
            },
            else => {
                const x = c.number(a);
                const y = c.number(b);
                if ((x == null) != (y == null)) return x != null;
                if (x != null and x.? != y.?) return if (c.reverse) x.? > y.? else x.? < y.?;
            },
        }
        return std.mem.order(u8, a.path, b.path) == .lt;
    }
};

fn writeMatch(w: *Io.Writer, o: Options, first: bool, path: []const u8, size: u64, info: info_mod.Info) Io.Writer.Error!void {
    if (o.json != null) {
        try root.pipeline.separate(w, o.json, first);
        try info_mod.writeJson(w, path, size, info);
        return root.pipeline.finish(w, o.json);
    }
    if (o.nul) {
        try w.writeAll(path);
        try w.writeByte(0);
        return;
    }
    try safe_text.writeLine(w, path, true);
}

test "audio extensions are matched ignoring case" {
    const t = std.testing;
    try t.expect(isAudioName("a.FLAC"));
    try t.expect(isAudioName("x.tar.mp3"));
    try t.expect(!isAudioName("mp3"));
    try t.expect(!isAudioName("a.m4a"));
}

test "sorting puts files without the value last in either direction" {
    const t = std.testing;
    const mk = struct {
        fn f(path: []const u8, artist: ?[]const u8) info_mod.File {
            return .{ .path = path, .size = 1, .info = .{ .format = .mp3, .codec = "mp3", .tags = .{ .artist = artist } } };
        }
    }.f;
    var items = [_]info_mod.File{ mk("1", "b"), mk("2", null), mk("3", "A") };
    std.mem.sort(info_mod.File, &items, SortCtx{ .key = .artist, .reverse = false }, SortCtx.less);
    try t.expectEqualStrings("3", items[0].path);
    try t.expectEqualStrings("2", items[2].path);
    std.mem.sort(info_mod.File, &items, SortCtx{ .key = .artist, .reverse = true }, SortCtx.less);
    try t.expectEqualStrings("1", items[0].path);
    try t.expectEqualStrings("2", items[2].path);
}

test "agrep lists names without controls, -0 keeps them exact" {
    const t = std.testing;
    const i: info_mod.Info = .{ .format = .mp3, .codec = "mp3" };
    for (safe_text.hostile) |c| {
        var buf: [256]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try writeMatch(&w, .{}, true, c.in, 1, i);
        try t.expectEqualStrings(c.out, w.buffered()[0 .. w.buffered().len - 1]);
    }
    var buf: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{ .nul = true }, true, "a\u{9b}2J", 1, i);
    try t.expectEqualStrings("a\u{9b}2J\x00", w.buffered());
}
