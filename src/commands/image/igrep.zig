// SPDX-License-Identifier: GPL-2.0-or-later
//! igrep: list the images whose headers match the given criteria. Uses the
//! same header reader as iinfo; no pixels are decoded.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const getopt = core.getopt;
const root = @import("../../root.zig");
const info_mod = root.media.image.info;
const filter_mod = root.media.image.filter;
const report = root.media.image.report;

/// Most headers fit in the first few KiB, so that is read first: on a large
/// collection reading more of every file dominates the run time.
const first_read_bytes = 4096;
/// A JPEG's frame header can follow several large metadata segments, so JPEGs
/// whose header was not in the first read get up to this much.
const header_bytes = 256 * 1024;
/// Largest JSON input read with --from-json.
const max_json_bytes = 256 * 1024 * 1024;

const help_text =
    \\Usage: igrep [OPTION]... [FILE|DIRECTORY]...
    \\List the images whose headers match all the given criteria. Pixels are not
    \\decoded. With no operand, the current directory is searched. Files that are
    \\not images are never listed (not even with -v).
    \\
    \\Criteria:
    \\  -f, --format=LIST       png, jpeg (jpg), gif, bmp, webp, qoi, netpbm
    \\                            (pnm, pbm, pgm, ppm, pam), comma separated
    \\      --min-width=N  --max-width=N     pixels, inclusive
    \\      --min-height=N --max-height=N
    \\      --min-pixels=N --max-pixels=N    width x height
    \\      --alpha, --no-alpha              has / lacks an alpha channel
    \\                                         (unknown matches neither)
    \\      --orientation=NAME               landscape, portrait or square
    \\      --animated, --no-animated        WebP only so far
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
    \\  -j, --json              write a JSON array of objects (as iinfo --json);
    \\                            with -c, {"count":N}
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\Output order follows the directory and is not sorted. Without -0, control
    \\characters in names are shown as '?'.
    \\
    \\Exit status: 0 an image matched; 1 none matched; 2 usage error or a file
    \\could not be read; 4 output error.
    \\
;

const Options = struct {
    filter: filter_mod.Filter = .{},
    recursive: bool = false,
    invert: bool = false,
    count_only: bool = false,
    nul: bool = false,
    json: bool = false,
    from_json: bool = false,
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

pub fn main(ctx: cli.Context) u8 {
    var o: Options = .{};
    var p = getopt.Parser.init(ctx, "f:rvc0jJ", &.{
        .{ .name = "format", .arg = .required, .id = 'f' },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "invert", .id = 'v' },
        .{ .name = "count", .id = 'c' },
        .{ .name = "null", .id = '0' },
        .{ .name = "json", .id = 'j' },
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
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |opt| switch (opt.id) {
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "igrep (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            'f' => o.filter.formats = filter_mod.parseFormats(opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid format list: '{s}'", .{opt.arg.?});
                return 2;
            },
            'r' => o.recursive = true,
            'v' => o.invert = true,
            'c' => o.count_only = true,
            '0' => o.nul = true,
            'j' => o.json = true,
            'J' => o.from_json = true,
            id_min_width, id_max_width, id_min_height, id_max_height, id_min_pixels, id_max_pixels, id_min_iso, id_max_iso => {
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
                    else => o.filter.max_pixels = n,
                }
            },
            id_alpha => o.filter.alpha = true,
            id_no_alpha => o.filter.alpha = false,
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

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    var run: Run = .{ .ctx = ctx, .o = o, .w = &out.interface };
    run.header = ctx.gpa.alloc(u8, header_bytes) catch {
        cli.warn(ctx, "out of memory", .{});
        return 2;
    };
    defer ctx.gpa.free(run.header);

    if (o.json and !o.count_only) run.w.writeByte('[') catch return 4;
    const operands = p.operands.items;
    if (o.from_json) {
        if (operands.len != 0) {
            getopt.usageError(ctx, "--from-json reads standard input and takes no file operands", .{});
            return 2;
        }
        run.fromJson();
    } else if (operands.len == 0) {
        run.searchOperand(".");
    } else for (operands) |path| run.searchOperand(path);
    if (run.failed_output) return 4;

    if (o.count_only) {
        (if (o.json) run.w.print("{{\"count\":{d}}}\n", .{run.matches}) else run.w.print("{d}\n", .{run.matches})) catch return 4;
    } else if (o.json) run.w.writeAll("]\n") catch return 4;
    run.w.flush() catch return 4;
    if (run.errors) return 2;
    return if (run.matches > 0) 0 else 1;
}

const Run = struct {
    ctx: cli.Context,
    o: Options,
    w: *Io.Writer,
    header: []u8 = &.{},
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
            r.checkFile(cwd, path, path);
            return;
        }
        var dir = cwd.openDir(r.ctx.io, path, .{ .iterate = true }) catch |e| {
            r.fail(path, e);
            return;
        };
        defer dir.close(r.ctx.io);
        var walker = dir.walkSelectively(r.ctx.gpa) catch {
            cli.warn(r.ctx, "out of memory", .{});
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
                        cli.warn(r.ctx, "{s}/{s}: path too long", .{ prefix, entry.path });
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
            error.FileNotFound => cli.warn(r.ctx, "{s}: no such file or directory", .{path}),
            error.AccessDenied, error.PermissionDenied => cli.warn(r.ctx, "{s}: permission denied", .{path}),
            else => cli.warn(r.ctx, "{s}: {s}", .{ path, @errorName(e) }),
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
        const wants_exif = r.o.filter.needsExif();
        const first: usize = if (wants_exif) header_bytes else first_read_bytes;
        var n = file.readPositionalAll(r.ctx.io, r.header[0..first], 0) catch |e| {
            r.fail(shown, e);
            return;
        };
        var found = info_mod.read(r.header[0..n]);
        if (found == null and n == first and first == first_read_bytes and root.media.image.format.sniff(r.header[0..n]) == .jpeg) {
            n = file.readPositionalAll(r.ctx.io, r.header, 0) catch |e| {
                r.fail(shown, e);
                return;
            };
            found = info_mod.read(r.header[0..n]);
        }
        const info = found orelse return; // not an image
        const x = if (wants_exif) root.media.image.exif.read(r.header[0..n], info.format) else null;
        if (r.o.filter.matchesExif(info, x) == r.o.invert) return;
        r.matches += 1;
        if (r.o.count_only) return;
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
                error.StreamTooLong => cli.warn(r.ctx, "standard input: larger than {d} MiB", .{max_json_bytes >> 20}),
                else => cli.warn(r.ctx, "standard input: read failed", .{}),
            }
            r.errors = true;
            return;
        };
        defer r.ctx.gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(r.ctx.gpa);
        defer arena.deinit();
        const files = report.parseJson(arena.allocator(), bytes) catch |e| {
            switch (e) {
                error.InvalidJson => cli.warn(r.ctx, "standard input: not a JSON array of image objects as written by iinfo or igrep --json", .{}),
                error.OutOfMemory => cli.warn(r.ctx, "out of memory", .{}),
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

    fn print(r: *Run, shown: []const u8, size: u64, info: info_mod.Info, x: ?root.media.image.exif.Exif) Io.Writer.Error!void {
        try writeMatch(r.w, r.o, r.matches == 1, shown, size, info, x);
    }
};

fn writeMatch(w: *Io.Writer, o: Options, first: bool, shown: []const u8, size: u64, info: info_mod.Info, x: ?root.media.image.exif.Exif) Io.Writer.Error!void {
    if (o.json) {
        if (!first) try w.writeByte(',');
        try report.writeJson(w, .{ .path = shown, .size = size, .info = info, .exif = x });
        return;
    }
    if (o.nul) {
        try w.writeAll(shown);
        try w.writeByte(0);
        return;
    }
    for (shown) |b| try w.writeByte(if (b < 0x20 or b == 0x7f) '?' else b);
    try w.writeByte('\n');
}

test "plain output hides control bytes, -0 keeps names exact, json is an object list" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    const i: info_mod.Info = .{ .format = .png, .width = 2, .height = 1 };

    var w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{}, true, "a\x1b[2Jb", 7, i, null);
    try t.expectEqualStrings("a?[2Jb\n", w.buffered());

    w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{ .nul = true }, true, "a\nb", 7, i, null);
    try t.expectEqualStrings("a\nb\x00", w.buffered());

    w = Io.Writer.fixed(&buf);
    try writeMatch(&w, .{ .json = true }, true, "x.png", 7, i, null);
    try writeMatch(&w, .{ .json = true }, false, "y.png", 8, i, null);
    try t.expect(std.mem.startsWith(u8, w.buffered(), "{\"file\":\"x.png\""));
    try t.expect(std.mem.indexOf(u8, w.buffered(), "},{\"file\":\"y.png\"") != null);
}
