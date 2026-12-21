// SPDX-License-Identifier: GPL-2.0-or-later
//! igrep: list the images whose headers match the given criteria. Uses the
//! same header reader as iinfo; no pixels are decoded.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const info_mod = root.media.image.info;
const filter_mod = root.media.image.filter;
const report = root.media.image.report;
const phash = root.media.image.phash;

/// Most headers fit in the first few KiB, so that is read first: on a large
/// collection reading more of every file dominates the run time.
const first_read_bytes = 4096;
/// A JPEG's frame header can follow several large metadata segments, so JPEGs
/// whose header was not in the first read get up to this much.
const header_bytes = 256 * 1024;
/// Largest file `--duplicates` reads and decodes.
const max_decode_bytes = 64 * 1024 * 1024;
/// Largest JSON input read with --from-json.
const max_json_bytes = 256 * 1024 * 1024;

const help_text =
    \\Usage: igrep [OPTION]... [FILE|DIRECTORY]...
    \\List the images whose headers match all the given criteria. Pixels are not
    \\decoded. With no operand, the current directory is searched. Files that are
    \\not images are never listed (not even with -v).
    \\
    \\Criteria:
    \\  -f, --format=LIST       png, jpeg (jpg), gif, bmp, webp, qoi, tiff, tga, pcx, svg, netpbm
    \\                            (pnm, pbm, pgm, ppm, pam), comma separated
    \\      --min-width=N  --max-width=N     pixels, inclusive
    \\      --min-height=N --max-height=N
    \\      --min-pixels=N --max-pixels=N    width x height
    \\      --alpha, --no-alpha              has / lacks an alpha channel
    \\                                         (unknown matches neither)
    \\      --orientation=NAME               landscape, portrait or square
    \\      --animated, --no-animated        WebP only so far
    \\
    \\      --icc=TEXT                       text in the colour profile name, ignoring case
    \\      --min-dpi=N, --max-dpi=N         horizontal density (images without one
    \\                                         do not match)
    \\      --min-frames=N, --max-frames=N   animation frames (when the header says)
    \\
    \\EXIF criteria (JPEG, PNG and WebP; an image without the data does not match):
    \\      --camera=TEXT, --lens=TEXT       text in "make model" / the lens,
    \\                                         ignoring case
    \\      --taken-after=DATE               taken at or after DATE
    \\      --taken-before=DATE              taken before DATE
    \\                                         DATE: YYYY-MM-DD[ HH:MM[:SS]]
    \\      --has-gps, --no-gps              has / lacks a GPS position
    \\      --has-exif, --no-exif            has / lacks EXIF data
    \\      --min-iso=N, --max-iso=N
    \\
    \\Any metadata, custom included (EXIF tags, XMP, IPTC, PNG text chunks, comments):
    \\      --meta=KEY[=TEXT]    some entry named KEY (ignoring case; * stands for
    \\                             any characters; group:KEY names the group, such as
    \\                             png, xmp, exif, iptc, gif, jpeg) and, with TEXT,
    \\                             a value that holds TEXT; --meta=KEY needs only
    \\                             the key and --meta==TEXT any key; repeat for more
    \\      --meta-text=TEXT     some value holds TEXT
    \\                             (iinfo --all lists what there is to search)
    \\
    \\Behaviour:
    \\  -r, --recursive         descend into directories (symbolic links are
    \\                            not followed)
    \\  -v, --invert            list images that do NOT match
    \\  -c, --count             print only the number of matching images
    \\  -0, --null              end each name with NUL instead of newline
    \\  -J, --from-json         read the JSON that iinfo --json or igrep --json wrote
    \\                            from standard input instead of searching files;
    \\                            the criteria are applied to those objects
    \\                            (no operands; the files are not opened)
    \\      --sort=KEY          list sorted by name, size, width, height, pixels,
    \\                            format or taken (images without a date last)
    \\      --reverse           reverse the sort order
    \\      --format-string=FMT print FMT for each match instead of its name. %p path,
    \\                            %f format, %w width, %h height, %P pixels, %s file
    \\                            size, %c colour, %a alpha, %d dpi, %F frames, %i
    \\                            colour profile, %C camera, %L lens, %t date taken,
    \\                            %I ISO, %% a percent sign; \\n \\t \\\\ escapes. Unknown
    \\                            values print as -. Ends each record with a newline
    \\                            (NUL with -0). Not with --json.
    \\      --duplicates        instead of the images, list groups of near-duplicate
    \\                            pictures among the matches, one group after another
    \\                            separated by an empty line. Decodes every match, so
    \\                            it is slow on large collections.
    \\      --distance=N        how many of the 64 bits of the perceptual hash may
    \\                            differ within a group (0-32, default 6)
    \\  -j, --json[=lines]      write a JSON array of objects (as iinfo --json);
    \\                            with -c, {"count":N,"total":true}
    \\      --json-in           files from JSON records on stdin
    \\  -h, --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\Without --sort the output order follows the directory. Without -0, control
    \\characters in names are shown as '?'.
    \\
    \\Exit status: 0 an image matched; 1 none matched; 2 usage error or a file
    \\could not be read; 4 output error.
    \\
    \\Examples:
    \\  igrep -r -f png,jpg --orientation=landscape --min-width=3000 ~/Pictures
    \\
    \\See igrep(1) in the manual (man igrep).
    \\
;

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
    format_string: ?[]const u8 = null,
    duplicates: bool = false,
    distance: u7 = 6,
    /// `--meta` and `--meta-text`: each must be met by some metadata entry.
    queries: [max_queries]root.media.meta.Query = undefined,
    n_queries: usize = 0,

    fn wantedMeta(o: *const Options) []const root.media.meta.Query {
        return o.queries[0..o.n_queries];
    }
};

const max_queries = 16;

const SortKey = enum {
    name,
    size,
    width,
    height,
    pixels,
    format,
    taken,
};

const id_min_width = 1100;
const id_max_width = 1101;
const id_min_height = 1102;
const id_max_height = 1103;
const id_min_pixels = 1104;
const id_max_pixels = 1105;
const id_alpha = 1106;
const id_no_alpha = 1107;
const id_orientation = 1108;
const id_animated = 1109;
const id_no_animated = 1110;
const id_camera = 1111;
const id_lens = 1112;
const id_taken_after = 1113;
const id_taken_before = 1114;
const id_has_gps = 1115;
const id_no_gps = 1116;
const id_has_exif = 1117;
const id_no_exif = 1118;
const id_min_iso = 1119;
const id_max_iso = 1120;
const id_icc = 1121;
const id_min_dpi = 1122;
const id_max_dpi = 1123;
const id_min_frames = 1124;
const id_max_frames = 1125;
const id_sort = 1126;
const id_reverse = 1127;
const id_format_string = 1128;
const id_duplicates = 1129;
const id_distance = 1130;
const id_meta = 1131;
const id_meta_text = 1132;

pub fn main(ctx: cli.Context) u8 {
    var o: Options = .{};
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hf:rvc0jJ", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "format", .arg = .required, .id = 'f' },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "invert", .id = 'v' },
        .{ .name = "count", .id = 'c' },
        .{ .name = "null", .id = '0' },
        .{ .name = "json", .arg = .optional, .id = 'j' },
        .{ .name = "from-json", .id = 'J' },
        .{ .name = "min-width", .arg = .required, .id = id_min_width },
        .{ .name = "max-width", .arg = .required, .id = id_max_width },
        .{ .name = "min-height", .arg = .required, .id = id_min_height },
        .{ .name = "max-height", .arg = .required, .id = id_max_height },
        .{ .name = "min-pixels", .arg = .required, .id = id_min_pixels },
        .{ .name = "max-pixels", .arg = .required, .id = id_max_pixels },
        .{ .name = "alpha", .id = id_alpha },
        .{ .name = "no-alpha", .id = id_no_alpha },
        .{ .name = "orientation", .arg = .required, .id = id_orientation },
        .{ .name = "animated", .id = id_animated },
        .{ .name = "no-animated", .id = id_no_animated },
        .{ .name = "camera", .arg = .required, .id = id_camera },
        .{ .name = "lens", .arg = .required, .id = id_lens },
        .{ .name = "taken-after", .arg = .required, .id = id_taken_after },
        .{ .name = "taken-before", .arg = .required, .id = id_taken_before },
        .{ .name = "has-gps", .id = id_has_gps },
        .{ .name = "no-gps", .id = id_no_gps },
        .{ .name = "has-exif", .id = id_has_exif },
        .{ .name = "no-exif", .id = id_no_exif },
        .{ .name = "min-iso", .arg = .required, .id = id_min_iso },
        .{ .name = "max-iso", .arg = .required, .id = id_max_iso },
        .{ .name = "icc", .arg = .required, .id = id_icc },
        .{ .name = "min-dpi", .arg = .required, .id = id_min_dpi },
        .{ .name = "max-dpi", .arg = .required, .id = id_max_dpi },
        .{ .name = "min-frames", .arg = .required, .id = id_min_frames },
        .{ .name = "max-frames", .arg = .required, .id = id_max_frames },
        .{ .name = "meta", .arg = .required, .id = id_meta },
        .{ .name = "meta-text", .arg = .required, .id = id_meta_text },
        .{ .name = "sort", .arg = .required, .id = id_sort },
        .{ .name = "reverse", .id = id_reverse },
        .{ .name = "duplicates", .id = id_duplicates },
        .{ .name = "distance", .arg = .required, .id = id_distance },
        .{ .name = "format-string", .arg = .required, .id = id_format_string },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |opt| switch (opt.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "igrep (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'f' => o.filter.formats = filter_mod.parseFormats(opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid format list: '{s}'", .{opt.arg.?});
                return 2;
            },
            'r' => o.recursive = true,
            'v' => o.invert = true,
            'c' => o.count_only = true,
            '0' => o.nul = true,
            'j' => o.json = root.pipeline.jsonValue(ctx, opt.arg) orelse return 2,
            'J' => o.from_json = true,
            id_min_width, id_max_width, id_min_height, id_max_height, id_min_pixels, id_max_pixels, id_min_iso, id_max_iso, id_min_dpi, id_max_dpi, id_min_frames, id_max_frames => {
                const n = std.fmt.parseInt(u64, opt.arg.?, 10) catch {
                    getopt.usageError(ctx, "invalid number: '{s}'", .{opt.arg.?});
                    return 2;
                };
                const n32: u32 = @intCast(@min(n, std.math.maxInt(u32)));
                switch (opt.id) {
                    id_min_width => o.filter.min_width = n32,
                    id_max_width => o.filter.max_width = n32,
                    id_min_height => o.filter.min_height = n32,
                    id_max_height => o.filter.max_height = n32,
                    id_min_pixels => o.filter.min_pixels = n,
                    id_min_iso => o.filter.min_iso = n32,
                    id_max_iso => o.filter.max_iso = n32,
                    id_min_dpi => o.filter.min_dpi = n32,
                    id_max_dpi => o.filter.max_dpi = n32,
                    id_min_frames => o.filter.min_frames = n32,
                    id_max_frames => o.filter.max_frames = n32,
                    else => o.filter.max_pixels = n,
                }
            },
            id_alpha => o.filter.alpha = true,
            id_no_alpha => o.filter.alpha = false,
            id_icc => o.filter.icc = opt.arg.?,
            id_sort => o.sort = std.meta.stringToEnum(SortKey, opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid sort key: '{s}' (use name, size, width, height, pixels, format or taken)", .{opt.arg.?});
                return 2;
            },
            id_reverse => o.reverse = true,
            id_duplicates => o.duplicates = true,
            id_distance => {
                const n = std.fmt.parseInt(u7, opt.arg.?, 10) catch 100;
                if (n > 32) {
                    getopt.usageError(ctx, "invalid distance: '{s}' (use 0 to 32)", .{opt.arg.?});
                    return 2;
                }
                o.distance = @intCast(n);
            },
            id_format_string => {
                if (!validFormat(opt.arg.?)) {
                    getopt.usageError(ctx, "invalid format string: '{s}'", .{opt.arg.?});
                    return 2;
                }
                o.format_string = opt.arg.?;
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
            id_camera => o.filter.camera = opt.arg.?,
            id_lens => o.filter.lens = opt.arg.?,
            id_taken_after, id_taken_before => {
                const d = filter_mod.parseDate(opt.arg.?) orelse {
                    getopt.usageError(ctx, "invalid date: '{s}' (use YYYY-MM-DD, optionally with HH:MM or HH:MM:SS)", .{opt.arg.?});
                    return 2;
                };
                if (opt.id == id_taken_after) o.filter.taken_after = d else o.filter.taken_before = d;
            },
            id_has_gps => o.filter.gps = true,
            id_no_gps => o.filter.gps = false,
            id_has_exif => o.filter.has_exif = true,
            id_no_exif => o.filter.has_exif = false,
            id_animated => o.filter.animated = true,
            id_no_animated => o.filter.animated = false,
            id_orientation => o.filter.orientation = filter_mod.Orientation.parse(opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid orientation: '{s}' (use landscape, portrait or square)", .{opt.arg.?});
                return 2;
            },
            else => unreachable,
        },
    };

    if (o.format_string != null and o.json != null) {
        getopt.usageError(ctx, "--format-string cannot be used with --json", .{});
        return 2;
    }
    if (o.duplicates and o.json == .lines) {
        getopt.usageError(ctx, "--duplicates writes groups, which --json=lines cannot", .{});
        return 2;
    }
    if (o.duplicates and (o.from_json or o.sort != null or o.format_string != null)) {
        getopt.usageError(ctx, "--duplicates cannot be combined with --from-json, --sort or --format-string", .{});
        return 2;
    }
    if (o.n_queries > 0 and o.from_json) {
        getopt.usageError(ctx, "--meta and --meta-text read the files, so they cannot be combined with --from-json", .{});
        return 2;
    }
    if (o.reverse and o.sort == null) {
        getopt.usageError(ctx, "--reverse needs --sort", .{});
        return 2;
    }
    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    var run: Run = .{ .ctx = ctx, .o = o, .w = &out.interface, .arena = std.heap.ArenaAllocator.init(ctx.gpa) };
    defer run.arena.deinit();
    run.header = ctx.gpa.alloc(u8, header_bytes) catch {
        safe_text.warn(ctx, "out of memory", .{});
        return 2;
    };
    defer ctx.gpa.free(run.header);

    if (!o.count_only) root.pipeline.begin(run.w, o.json) catch return 4;
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const operands = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .nothing = 1 })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (o.from_json) {
        if (operands.len != 0) {
            getopt.usageError(ctx, "--from-json reads standard input and takes no file operands", .{});
            return 2;
        }
        run.fromJson();
    } else if (operands.len == 0) {
        run.searchOperand(".");
    } else for (operands) |path| run.searchOperand(path);
    if (!run.failed_output) {
        if (o.duplicates) run.printDuplicates() else run.printSorted();
    }
    if (run.failed_output) return 4;
    const found = if (o.duplicates) run.groups else run.matches;

    if (o.count_only) {
        (if (o.json != null) run.w.print("{{\"count\":{d},\"total\":true}}\n", .{found}) else run.w.print("{d}\n", .{found})) catch return 4;
    } else root.pipeline.end(run.w, o.json) catch return 4;
    run.w.flush() catch return 4;
    if (run.errors) return 2;
    return if (found > 0) 0 else 1;
}

const Run = struct {
    ctx: cli.Context,
    o: Options,
    w: *Io.Writer,
    header: []u8 = &.{},
    matches: u64 = 0,
    errors: bool = false,
    failed_output: bool = false,
    /// Matches held back for sorting; strings and paths belong to `arena`.
    arena: std.heap.ArenaAllocator,
    held: std.ArrayList(Held) = .empty,
    /// Duplicate groups found.
    groups: u64 = 0,

    fn searchOperand(r: *Run, path: []const u8) void {
        const cwd = Io.Dir.cwd();
        const st = cwd.statFile(r.ctx.io, path, .{}) catch |e| {
            r.fail(path, e);
            return;
        };
        if (st.kind != .directory) {
            r.checkFile(cwd, path, path);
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
            // After an error the walker has dropped the directory that failed,
            // so the search can go on with the rest.
            const entry = (walker.next(r.ctx.io) catch |e| {
                r.fail(path, e);
                continue;
            }) orelse break;
            switch (entry.kind) {
                .directory => if (r.o.recursive) walker.enter(r.ctx.io, entry) catch |e| r.fail(entry.path, e),
                .file => {
                    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const shown = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ prefix, entry.path }) catch {
                        safe_text.warn(r.ctx, "{s}/{s}: path too long", .{ prefix, entry.path });
                        r.errors = true;
                        continue;
                    };
                    r.checkFile(entry.dir, entry.basename, shown);
                },
                else => {}, // symbolic links, devices, sockets: not followed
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

    /// Read the header of `name` in `dir` and report it if it is an image
    /// that matches. `shown` is the name to print.
    fn checkFile(r: *Run, dir: Io.Dir, name: []const u8, shown: []const u8) void {
        const file = dir.openFile(r.ctx.io, name, .{}) catch |e| {
            r.fail(shown, e);
            return;
        };
        defer file.close(r.ctx.io);
        // EXIF can lie further into the file than the image header does.
        const wants_meta = r.o.n_queries > 0;
        const wants_exif = r.o.filter.needsExif() or wants_meta;
        const first: usize = if (wants_exif) header_bytes else first_read_bytes;
        var n = file.readPositionalAll(r.ctx.io, r.header[0..first], 0) catch |e| {
            r.fail(shown, e);
            return;
        };
        var found = info_mod.read(r.header[0..n]);
        // Where later bytes tell more (a GIF's frames, a PNG's chunks after a large
        // profile, a JPEG's markers), the rest of the header is read too.
        const later = if (root.media.image.format.sniff(r.header[0..n])) |f| switch (f) {
            .png, .gif, .jpeg, .webp, .svg => true,
            else => false,
        } else false;
        if (n == first and first == first_read_bytes and later) {
            n = file.readPositionalAll(r.ctx.io, r.header, 0) catch |e| {
                r.fail(shown, e);
                return;
            };
            found = info_mod.read(r.header[0..n]);
        }
        const info = found orelse return; // not an image
        const x = if (wants_exif) root.media.image.exif.read(r.header[0..n], info.format) else null;
        var ok = r.o.filter.matchesExif(info, x);
        if (ok and wants_meta) {
            var scratch: std.heap.ArenaAllocator = .init(r.ctx.gpa);
            defer scratch.deinit();
            const entries = root.media.image.meta.collect(scratch.allocator(), r.header[0..n], info) catch {
                r.fail(shown, error.OutOfMemory);
                return;
            };
            ok = root.media.meta.matchesAll(entries, r.o.wantedMeta());
        }
        if (ok == r.o.invert) return;
        r.matches += 1;
        if (r.o.count_only and !r.o.duplicates) return;
        const size = (file.stat(r.ctx.io) catch {
            r.fail(shown, error.StatFailed);
            return;
        }).size;
        r.print(shown, size, info, x) catch {
            r.failed_output = true;
        };
    }

    /// `--from-json`: apply the criteria to objects read from standard input.
    fn fromJson(r: *Run) void {
        var rbuf: [4096]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(r.ctx.io, &rbuf);
        const bytes = stdin.interface.allocRemaining(r.ctx.gpa, .limited(max_json_bytes)) catch |e| {
            switch (e) {
                error.StreamTooLong => safe_text.warn(r.ctx, "standard input: larger than {d} MiB", .{max_json_bytes >> 20}),
                else => safe_text.warn(r.ctx, "standard input: read failed", .{}),
            }
            r.errors = true;
            return;
        };
        defer r.ctx.gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(r.ctx.gpa);
        defer arena.deinit();
        const files = report.parseJson(arena.allocator(), root.pipeline.asArray(arena.allocator(), bytes)) catch |e| {
            switch (e) {
                error.InvalidJson => safe_text.warn(r.ctx, "standard input: not a JSON array of image objects as written by iinfo or igrep --json", .{}),
                error.OutOfMemory => safe_text.warn(r.ctx, "out of memory", .{}),
            }
            r.errors = true;
            return;
        };
        for (files) |f| {
            if (r.failed_output) return;
            if (r.o.filter.matchesExif(f.info, f.exif) == r.o.invert) continue;
            r.matches += 1;
            if (r.o.count_only) continue;
            r.print(f.path, f.size, f.info, f.exif) catch {
                r.failed_output = true;
            };
        }
    }

    /// Show a match now, or keep a copy of it when the output is sorted.
    fn print(r: *Run, shown: []const u8, size: u64, info: info_mod.Info, x: ?root.media.image.exif.Exif) Io.Writer.Error!void {
        if (r.o.sort == null and !r.o.duplicates) return writeMatch(r.w, r.o, r.matches == 1, shown, size, info, x);
        const a = r.arena.allocator();
        r.held.append(a, .{
            .path = a.dupe(u8, shown) catch return error.WriteFailed,
            .size = size,
            .info = info,
            .exif = if (x) |e| dupExif(a, e) catch return error.WriteFailed else null,
        }) catch return error.WriteFailed;
    }

    /// `--duplicates`: hash every held picture, join those within the
    /// distance, and print the groups of two or more.
    fn printDuplicates(r: *Run) void {
        const gpa = r.ctx.gpa;
        const items = r.held.items;
        const hashes = gpa.alloc(phash.Hash, items.len) catch return r.oom();
        defer gpa.free(hashes);
        const ok = gpa.alloc(bool, items.len) catch return r.oom();
        defer gpa.free(ok);
        const parent = gpa.alloc(usize, items.len) catch return r.oom();
        defer gpa.free(parent);
        for (items, 0..) |h, n| {
            parent[n] = n;
            ok[n] = false;
            hashes[n] = r.hashFile(h.path) orelse continue;
            ok[n] = true;
        }
        for (0..items.len) |a| {
            if (!ok[a]) continue;
            for (a + 1..items.len) |b| {
                if (ok[b] and phash.distance(hashes[a], hashes[b]) <= r.o.distance) unite(parent, a, b);
            }
        }
        // Groups in order of their first member.
        for (0..items.len) |first| {
            if (!ok[first] or find(parent, first) != first) continue;
            var members: u32 = 0;
            for (first..items.len) |n| {
                if (ok[n] and find(parent, n) == first) members += 1;
            }
            if (members < 2) continue;
            r.groups += 1;
            if (r.o.count_only) continue;
            r.writeGroup(first, parent, ok, r.groups == 1) catch {
                r.failed_output = true;
                return;
            };
        }
    }

    fn writeGroup(r: *Run, root_index: usize, parent: []usize, ok: []const bool, first_group: bool) Io.Writer.Error!void {
        const items = r.held.items;
        if (r.o.json != null) {
            if (!first_group) try r.w.writeByte(',');
            try r.w.writeByte('[');
        }
        var seen: u32 = 0;
        for (root_index..items.len) |n| {
            if (!ok[n] or find(parent, n) != root_index) continue;
            const h = items[n];
            if (r.o.json != null) {
                if (seen > 0) try r.w.writeByte(',');
                try report.writeJson(r.w, .{ .path = h.path, .size = h.size, .info = h.info, .exif = h.exif });
            } else {
                try writeMatch(r.w, r.o, false, h.path, h.size, h.info, h.exif);
            }
            seen += 1;
        }
        if (r.o.json != null) try r.w.writeByte(']') else try r.w.writeByte(if (r.o.nul) 0 else '\n');
    }

    fn oomNull(r: *Run) ?phash.Hash {
        r.oom();
        return null;
    }

    fn oom(r: *Run) void {
        safe_text.warn(r.ctx, "out of memory", .{});
        r.errors = true;
    }

    /// Perceptual hash of the picture in `path`; null (after a diagnostic) if
    /// it cannot be read or decoded.
    fn hashFile(r: *Run, path: []const u8) ?phash.Hash {
        const gpa = r.ctx.gpa;
        const data = Io.Dir.cwd().readFileAlloc(r.ctx.io, path, gpa, .limited(max_decode_bytes)) catch |e| {
            switch (e) {
                error.StreamTooLong => safe_text.warn(r.ctx, "{s}: larger than {d} MiB, not compared", .{ path, max_decode_bytes >> 20 }),
                else => r.fail(path, e),
            }
            return null;
        };
        defer gpa.free(data);
        const decoded = root.media.image.decode.decode(gpa, data) catch {
            safe_text.warn(r.ctx, "{s}: cannot decode, not compared", .{path});
            r.errors = true;
            return null;
        };
        // Upright, so a rotated copy of a photo still matches it.
        const fmt = root.media.image.format.sniff(data) orelse .png;
        const turn = if (root.media.image.exif.read(data, fmt)) |x| x.orientation else null;
        const img = root.media.image.orient.apply(gpa, decoded, turn) catch {
            decoded.deinit(gpa);
            return r.oomNull();
        };
        defer img.deinit(gpa);
        return phash.dhash(gpa, img.rgba, @intCast(img.width), @intCast(img.height)) catch {
            safe_text.warn(r.ctx, "{s}: cannot hash, not compared", .{path});
            r.errors = true;
            return null;
        };
    }

    fn printSorted(r: *Run) void {
        const key = r.o.sort orelse return;
        const ctx: SortCtx = .{ .key = key, .reverse = r.o.reverse };
        std.mem.sort(Held, r.held.items, ctx, SortCtx.less);
        for (r.held.items, 0..) |h, n| {
            writeMatch(r.w, r.o, n == 0, h.path, h.size, h.info, h.exif) catch {
                r.failed_output = true;
                return;
            };
        }
    }
};

fn find(parent: []usize, n: usize) usize {
    var x = n;
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

/// Join the groups of `a` and `b`, keeping the earlier member as the root so
/// groups are listed in the order of their first picture.
fn unite(parent: []usize, a: usize, b: usize) void {
    const ra = find(parent, a);
    const rb = find(parent, b);
    if (ra == rb) return;
    if (ra < rb) parent[rb] = ra else parent[ra] = rb;
}

const Held = struct {
    path: []const u8,
    size: u64,
    info: info_mod.Info,
    exif: ?root.media.image.exif.Exif,
};

fn dupOpt(a: std.mem.Allocator, s: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    return if (s) |v| try a.dupe(u8, v) else null;
}

fn dupExif(a: std.mem.Allocator, e: root.media.image.exif.Exif) std.mem.Allocator.Error!root.media.image.exif.Exif {
    var c = e;
    c.make = try dupOpt(a, e.make);
    c.model = try dupOpt(a, e.model);
    c.lens_model = try dupOpt(a, e.lens_model);
    c.software = try dupOpt(a, e.software);
    c.date_taken = try dupOpt(a, e.date_taken);
    return c;
}

const SortCtx = struct {
    key: SortKey,
    reverse: bool,

    fn order(c: SortCtx, a: Held, b: Held) std.math.Order {
        return switch (c.key) {
            .name => std.mem.order(u8, a.path, b.path),
            .size => std.math.order(a.size, b.size),
            .width => std.math.order(a.info.width, b.info.width),
            .height => std.math.order(a.info.height, b.info.height),
            .pixels => std.math.order(a.info.pixels(), b.info.pixels()),
            .format => std.mem.order(u8, a.info.format.name(), b.info.format.name()),
            .taken => std.mem.order(u8, taken(a), taken(b)),
        };
    }

    fn taken(h: Held) []const u8 {
        return if (h.exif) |e| e.date_taken orelse "" else "";
    }

    fn has(c: SortCtx, h: Held) bool {
        return c.key != .taken or taken(h).len != 0;
    }

    fn less(c: SortCtx, a: Held, b: Held) bool {
        // Images without the value come last whichever way the order runs.
        if (c.has(a) != c.has(b)) return c.has(a);
        var o = c.order(a, b);
        if (c.reverse) o = o.invert();
        if (o == .eq) return std.mem.order(u8, a.path, b.path) == .lt;
        return o == .lt;
    }
};

/// True if `fmt` uses only known % codes.
fn validFormat(fmt: []const u8) bool {
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%') continue;
        i += 1;
        if (i >= fmt.len or std.mem.indexOfScalar(u8, "pfwhPscadFiCLtI%", fmt[i]) == null) return false;
    }
    return true;
}

fn dash(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeByte('-');
}

fn optNum(w: *Io.Writer, v: anytype) Io.Writer.Error!void {
    if (v) |n| try w.print("{d}", .{n}) else try dash(w);
}

fn optText(w: *Io.Writer, v: ?[]const u8) Io.Writer.Error!void {
    if (v) |t| try info_mod.writeSafe(w, t) else try dash(w);
}

fn writeFormatted(w: *Io.Writer, o: Options, fmt: []const u8, shown: []const u8, size: u64, info: info_mod.Info, x: ?root.media.image.exif.Exif) Io.Writer.Error!void {
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        const c = fmt[i];
        if (c == '\\' and i + 1 < fmt.len) {
            i += 1;
            switch (fmt[i]) {
                'n' => try w.writeByte('\n'),
                't' => try w.writeByte('\t'),
                '\\' => try w.writeByte('\\'),
                else => {
                    try w.writeByte('\\');
                    try w.writeByte(fmt[i]);
                },
            }
            continue;
        }
        if (c != '%') {
            try w.writeByte(c);
            continue;
        }
        i += 1;
        switch (fmt[i]) {
            'p' => if (o.nul) try w.writeAll(shown) else try info_mod.writeSafe(w, shown),
            'f' => try w.writeAll(info.format.name()),
            'w' => try w.print("{d}", .{info.width}),
            'h' => try w.print("{d}", .{info.height}),
            'P' => try w.print("{d}", .{info.pixels()}),
            's' => try w.print("{d}", .{size}),
            'c' => try optText(w, info.color),
            'a' => try w.writeAll(if (info.alpha) |v| (if (v) "yes" else "no") else "-"),
            'd' => try optNum(w, info.dpi_x),
            'F' => try optNum(w, info.frames),
            'i' => try optText(w, info.icc()),
            'C' => {
                if (x) |e| {
                    if (e.make != null or e.model != null) {
                        try info_mod.writeSafe(w, e.make orelse "");
                        if (e.make != null and e.model != null) try w.writeByte(' ');
                        try info_mod.writeSafe(w, e.model orelse "");
                    } else try dash(w);
                } else try dash(w);
            },
            'L' => try optText(w, if (x) |e| e.lens_model else null),
            't' => try optText(w, if (x) |e| e.date_taken else null),
            'I' => try optNum(w, if (x) |e| e.iso else null),
            '%' => try w.writeByte('%'),
            else => unreachable,
        }
    }
    try w.writeByte(if (o.nul) 0 else '\n');
}

fn writeMatch(w: *Io.Writer, o: Options, first: bool, shown: []const u8, size: u64, info: info_mod.Info, x: ?root.media.image.exif.Exif) Io.Writer.Error!void {
    if (o.json != null) {
        try root.pipeline.separate(w, o.json, first);
        try report.writeJson(w, .{ .path = shown, .size = size, .info = info, .exif = x });
        return root.pipeline.finish(w, o.json);
    }
    if (o.format_string) |fmt| return writeFormatted(w, o, fmt, shown, size, info, x);
    if (o.nul) {
        try w.writeAll(shown);
        try w.writeByte(0);
        return;
    }
    try safe_text.writeLine(w, shown, true);
}

test "plain output hides control bytes, -0 keeps names exact, json is an object list" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    const i: info_mod.Info = .{ .format = .png, .width = 2, .height = 1 };

    var w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{}, true, "a\x1b[2Jb", 7, i, null);
    try t.expectEqualStrings("a?[2Jb\n", w.buffered());
    for (safe_text.hostile) |c| {
        var big: [256]u8 = undefined;
        var hw = Io.Writer.fixed(&big);
        try writeMatch(&hw, .{}, true, c.in, 7, i, null);
        try t.expectEqualStrings(c.out, hw.buffered()[0 .. hw.buffered().len - 1]);
    }
    w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{ .nul = true }, true, "b\u{9b}2J", 7, i, null);
    try t.expectEqualStrings("b\u{9b}2J\x00", w.buffered());

    w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{ .nul = true }, true, "a\nb", 7, i, null);
    try t.expectEqualStrings("a\nb\x00", w.buffered());

    w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{ .json = .array }, true, "x.png", 7, i, null);
    try writeMatch(&w, .{ .json = .array }, false, "y.png", 8, i, null);
    try t.expect(std.mem.startsWith(u8, w.buffered(), "{\"file\":\"x.png\""));
    try t.expect(std.mem.indexOf(u8, w.buffered(), "},{\"file\":\"y.png\"") != null);
}

test "format string codes, escapes and unknown values" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var i: info_mod.Info = .{ .format = .png, .width = 3, .height = 2, .alpha = true, .dpi_x = 72 };
    i.setIcc("sRGB");
    try writeFormatted(&w, .{}, "%p\t%f %wx%h %P %s %a %d %F %i %C %I 100%%", "a b", 9, i, null);
    try t.expectEqualStrings("a b\tPNG 3x2 6 9 yes 72 - sRGB - - 100%\n", w.buffered());
    try t.expect(validFormat("%p %%"));
    try t.expect(!validFormat("%z"));
    try t.expect(!validFormat("50%"));
}

test "sorting: by key, reversed, missing dates last, ties by name" {
    const t = std.testing;
    const mk = struct {
        fn f(path: []const u8, size: u64, date: ?[]const u8) Held {
            return .{ .path = path, .size = size, .info = .{ .format = .png, .width = 1, .height = 1 }, .exif = if (date) |d| .{ .date_taken = d } else null };
        }
    }.f;
    var items = [_]Held{ mk("b", 5, "2020:01:02 00:00:00"), mk("a", 5, null), mk("c", 1, "2019:01:01 00:00:00") };
    const c: SortCtx = .{ .key = .size, .reverse = false };
    std.mem.sort(Held, &items, c, SortCtx.less);
    try t.expectEqualStrings("c", items[0].path);
    try t.expectEqualStrings("a", items[1].path);
    const d: SortCtx = .{ .key = .taken, .reverse = true };
    std.mem.sort(Held, &items, d, SortCtx.less);
    try t.expectEqualStrings("b", items[0].path);
    try t.expectEqualStrings("c", items[1].path);
    try t.expectEqualStrings("a", items[2].path);
}

test "duplicate groups keep the earliest member as their root" {
    const t = std.testing;
    var parent = [_]usize{ 0, 1, 2, 3, 4 };
    unite(&parent, 3, 1);
    unite(&parent, 4, 3);
    try t.expectEqual(@as(usize, 1), find(&parent, 4));
    try t.expectEqual(@as(usize, 0), find(&parent, 0));
    try t.expectEqual(@as(usize, 2), find(&parent, 2));
    // With the earlier member given first, it is still the root.
    var second = [_]usize{ 0, 1, 2, 3, 4, 5 };
    unite(&second, 1, 3);
    try t.expectEqual(@as(usize, 1), find(&second, 3));
    // Two groups joined: the one holding the earliest member wins.
    unite(&second, 4, 5);
    unite(&second, 5, 3);
    try t.expectEqual(@as(usize, 1), find(&second, 5));
    unite(&second, 0, 4);
    try t.expectEqual(@as(usize, 0), find(&second, 5));
    try t.expectEqual(@as(usize, 0), find(&second, 1));
}
